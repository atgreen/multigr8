// Subscription usage (multigr8-6lz.1, multigr8-dmy.15): sessions' status lines
// report the account's 5-hour and 7-day windows; the sidebar's foot, beside "live",
// shows one reading of each per agent, amber from 80% and red from 90%, and an
// idle session's older snapshot doesn't move it back. Codex's notify hook reports
// its own account's windows, shown apart. A hundred sessions reporting the same
// reading tell the browsers once.
//
//   node tests/usage.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100, codex: [8]});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const reset = Math.floor(Date.now() / 1000) + 3 * 3600;
const week = reset + 4 * 86400;
const hook = (name, state, body) => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST", body: JSON.stringify(body),
  headers: {"Content-Type": "application/json",
            Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const report = (name, five, seven = 12, fiveReset = reset) => hook(name, "spend",
  {model: {display_name: "Opus"}, cost: {total_cost_usd: 0.1},
   rate_limits: {five_hour: {used_percentage: five, resets_at: fiveReset}, seven_day: {used_percentage: seven, resets_at: week}}});
// Codex's last token_count event, as its rollout holds it.
const codexReport = (name, percent) => hook(name, "usage",
  {type: "event_msg", payload: {type: "token_count",
   rate_limits: {limit_id: "codex", primary: {used_percent: percent, window_minutes: 10080, resets_at: week}, secondary: null}}});
const names = Array.from({length: 100}, (_, i) => `s-load-${String(i).padStart(4, "0")}`).filter((n) => n !== "s-load-0008");

// What browsers are told: count usage events on the stream.
let usageEvents = 0;
const stream = await fetch(`${it.base}/api/events`);
(async () => {
  const decoder = new TextDecoder();
  for await (const chunk of stream.body) usageEvents += (decoder.decode(chunk).match(/^event: usage$/gm) || []).length;
})().catch(() => {});
await until(() => usageEvents >= 1, 5);
const before = usageEvents;

await Promise.all(names.map((name) => report(name, 41.6)));
const usage = async () => (await fetch(`${it.base}/api/usage`)).json();
check(await until(async () => (await usage()).claude?.fiveHour?.percent === 42, 5), "Claude's account's 5-hour usage is 42%");
check((await usage()).claude?.sevenDay?.percent === 12, "and its week 12%");
check(!(await usage()).codex, "Codex has reported nothing yet");
await sleep(1000);
check(usageEvents - before === 1, `a hundred sessions reporting it tell the browser once (${usageEvents - before})`);

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 100, 30);
const meter = () => evaluate(`[...document.querySelectorAll("#usage .window")].map((w) =>
  w.closest("[data-agent]").dataset.agent + " " + w.className + ":" + w.textContent).join("|")`);
check(await until(async () => (await meter()) === "claude window:5h 42%|claude window:7d 12%", 5), `the sidebar shows both windows (${await meter()})`);
check(await evaluate(`!$("#usage").hidden && $("#usage").closest(".rail-foot")?.contains($("#connection"))`), "at the sidebar's foot, beside live");
check(await evaluate(`$("#usage [data-agent=claude] .usage-name").textContent`) === "Claude", "named by its agent");
check(/resets/.test(await evaluate(`$("#usage [data-window=fiveHour]").title`)), "when it resets, on hover");
check(await evaluate(`$("#usage [data-window=fiveHour] .meter-fill").style.width`) === "42%", "a bar as full as the window is used");
check(await evaluate(`$("#rail").scrollWidth <= $("#rail").clientWidth`), "it fits the sidebar, no sideways scroll");

await report("s-load-0007", 30);
await sleep(500);
check((await meter()).includes("5h 42%"), "an idle session's lower snapshot doesn't move it back");

await report("s-load-0003", 83);
check(await until(async () => /window high:5h 83%/.test(await meter()), 5), `amber from 80% (${await meter()})`);
await report("s-load-0003", 91.4);
check(await until(async () => /window full:5h 91%/.test(await meter()), 5), "red from 90%");

// After the reset, a new window starts low.
await report("s-load-0011", 2, 13, reset + 5 * 3600);
check(await until(async () => /window:5h 2%/.test(await meter()), 5), "a later window replaces it");

// Codex: its own account, its own line; Claude's stays as it was.
await codexReport("s-load-0008", 14);
check(await until(async () => (await usage()).codex?.sevenDay?.percent === 14, 5), "Codex's week is 14%");
check(await until(async () => (await meter()).includes("codex window:7d 14%"), 5), `Codex has its own line (${await meter()})`);
check((await meter()).startsWith("claude window:5h 2%"), "and Claude's is unchanged");
check(await evaluate(`Math.abs($("#usage [data-agent=codex] [data-window=sevenDay]").getBoundingClientRect().left -
                               $("#usage [data-agent=claude] [data-window=sevenDay]").getBoundingClientRect().left) < 1`),
      "each window in its own column, across agents");
// A Claude session's report of Codex's shape says nothing.
await hook("s-load-0001", "usage", {type: "event_msg", payload: {rate_limits: {primary: {used_percent: 99, window_minutes: 300, resets_at: week}}}});
await sleep(300);
check(!(await meter()).includes("99%"), "a session reports only its own agent's usage");

await cdp("Emulation.setDeviceMetricsOverride", {width: 390, height: 800, deviceScaleFactor: 2, mobile: true});
await sleep(300);
check(await evaluate(`document.documentElement.scrollWidth <= 390`), "no sideways scroll on a phone");
await evaluate(`$("#rail-toggle").click(); true`);
await sleep(300);
check(await evaluate(`$("#usage [data-window=fiveHour]").getBoundingClientRect().width > 0`), "the sidebar shows it there too");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

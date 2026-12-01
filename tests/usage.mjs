// Subscription usage (multigr8-6lz.1): sessions' status lines report the
// account's 5-hour and 7-day windows; the header shows one reading of each,
// amber from 80% and red from 90%, and an idle session's older snapshot doesn't
// move it back. A hundred sessions reporting the same reading tell the browsers
// once.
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

const it = await startGuiOnFake({sessions: 100, running: 100});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const reset = Math.floor(Date.now() / 1000) + 3 * 3600;
const week = reset + 4 * 86400;
const report = (name, five, seven = 12, fiveReset = reset) => fetch(`${it.hooks}/hook/${name}?state=spend`, {method: "POST",
  body: JSON.stringify({model: {display_name: "Opus"}, cost: {total_cost_usd: 0.1},
                        rate_limits: {five_hour: {used_percentage: five, resets_at: fiveReset},
                                      seven_day: {used_percentage: seven, resets_at: week}}}),
  headers: {"Content-Type": "application/json",
            Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const names = Array.from({length: 100}, (_, i) => `s-load-${String(i).padStart(4, "0")}`);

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
check(await until(async () => (await usage()).fiveHour?.percent === 42, 5), "the account's 5-hour usage is 42%");
check((await usage()).sevenDay?.percent === 12, "and its week 12%");
await sleep(1000);
check(usageEvents - before === 1, `a hundred sessions reporting it tell the browser once (${usageEvents - before})`);

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 100, 30);
const meter = () => evaluate(`[...document.querySelectorAll("#usage .window")].map((w) => w.className + ":" + w.textContent).join("|")`);
check(await until(async () => /5h 42% · resets .*\|.*7d 12%/.test(await meter()), 5), `the header shows both windows (${await meter()})`);
check(!(await evaluate(`$("#usage").hidden`)), "the meter is visible");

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

await cdp("Emulation.setDeviceMetricsOverride", {width: 390, height: 800, deviceScaleFactor: 2, mobile: true});
await sleep(300);
check(await evaluate(`document.documentElement.scrollWidth <= 390`), "no sideways scroll on a phone");
check(await evaluate(`$("#usage [data-window=fiveHour]").getBoundingClientRect().width > 0`), "where the 5-hour figure still shows");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

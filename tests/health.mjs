// Health (docs/prd.md, Phase 9): the health page shows the GUI's own figures,
// and a burst of hook requests with bad tokens raises one alert through the
// notification channel, not one per burst.
//
//   node tests/health.mjs
//
// A GUI on the fake API, with a local listener as its notification webhook, in
// headless Chrome.
import http from "node:http";
import {freePort, openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const alerts = [];
const notifyPort = await freePort();
http.createServer((request, response) => {
  let body = "";
  request.on("data", (c) => { body += c; });
  request.on("end", () => { alerts.push({title: request.headers.title, body}); response.end(); });
}).listen(notifyPort, "127.0.0.1");

const it = await startGuiOnFake({sessions: 3, running: 3,
  env: {MULTIGR8_NOTIFY_URL: `http://127.0.0.1:${notifyPort}/`, MULTIGR8_ALERT_HOOK_REFUSALS: "10"}});
const health = async () => (await fetch(`${it.base}/api/health`)).json();

let h = await health();
check(h.sessions === 3 && h.terminals === 0 && h.heapUsed > 0 && h.heapSize > h.heapUsed, "the figures: sessions, terminals, heap");
check(h.watches.some((w) => w.path.endsWith("/pods") && w.lag < 60), "each watch, heard from lately");
check(h.hookRefusedPerMinute === 0, "no hooks refused");

const burst = () => Promise.all(Array.from({length: 15}, () =>
  fetch(`${it.hooks}/hook/s-load-0000?state=finished`, {method: "POST", body: "", headers: {Authorization: "Bearer wrong"}})));
await burst();
check((await health()).hookRefusedPerMinute === 15, "a burst of 15 bad tokens is counted");
check(await until(() => alerts.length === 1, 15, 200), "and raises an alert through the notification channel");
check(alerts[0]?.body.includes("15 hook requests refused"), `saying what (${alerts[0]?.body})`);
await burst();
await sleep(12000);
check(alerts.length === 1, "a second burst soon after raises no second alert");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 3, 30);
check((await health()).eventStreams >= 1, "an open tab counts as an event stream");
await evaluate(`document.querySelector("#health").click(); true`);
check(await until(async () => (await evaluate(`document.querySelector("#drawer-body .health")?.textContent || ""`)).includes("Hooks refused, last minute30"), 5),
      "the Health page shows the refused hooks");
check(await evaluate(`[...document.querySelectorAll("#drawer-body .health tr.bad")].some((r) => r.textContent.startsWith("Hooks refused"))`),
      "marked as bad");
check(await evaluate(`document.querySelector("#drawer-body .health").textContent.includes("Watch pods")`), "and the watches");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

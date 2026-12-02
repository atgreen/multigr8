// The Network panel says what gr8s decided and what came of a request apart, groups
// repeats by where, decision and outcome, and keeps the raw events a click away
// (multigr8-dmy.7); it fills what a flow has and says what it lacks (multigr8-dvt).
// The Activity tab says the same, repeats in a row on one line.
//
//   node tests/network.mjs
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
await until(async () => (await evaluate("app.loaded")) === true, 30);

const flows = [
  {time: "2026-12-02T01:00:00Z", verdict: "FORWARDED", type: "http", host: "api.anthropic.com", port: 443, method: "POST", path: "/v1/messages", status: 200},
  {time: "2026-12-02T01:00:01Z", verdict: "FORWARDED", type: "http", host: "api.github.com", port: 443, method: "GET", path: "/user", status: 401},
  {time: "2026-12-02T01:00:02Z", verdict: "FORWARDED", type: "http", host: "api.github.com", port: 443, method: "GET", path: "/user", status: 401},
  {time: "2026-12-02T01:00:03Z", verdict: "FORWARDED", type: "http", host: "api.github.com", port: 443, method: "GET", path: "/user", status: 401},
  {time: "2026-12-02T01:00:04Z", verdict: "FORWARDED", address: "10.43.0.10", port: 53, protocol: "UDP", direction: "egress"},
  {time: "2026-12-02T01:00:05Z", verdict: "DROPPED", type: "egress", host: "evil.example", port: 443, reason: "POLICY"},
  {time: "2026-12-02T01:00:06Z", verdict: "PENDING", type: "egress", host: "pypi.org", port: 443},
];
await evaluate(`api = async () => ${JSON.stringify(flows)}; showNetwork("s"); true`);
const groups = () => evaluate(`[...document.querySelectorAll("#drawer-body table.flows tbody.flow-group")].map((tb) =>
  [...tb.querySelector("tr").children].slice(0, 4).map((td) => td.textContent))`);
check(await until(async () => (await groups()).length === 5, 5), `seven flows in five groups (${(await groups()).length})`);
const g = Object.fromEntries((await groups()).map((cells) => [cells[0], cells.slice(1)]));
check(g["api.github.com"]?.join("|") === "allowed|401 Unauthorized: authentication failed|3",
      `allowed by policy, refused by the server, three times, on one line: ${g["api.github.com"]}`);
check(g["evil.example"]?.join("|") === "denied: POLICY|not sent|1", `a policy denial, never sent: ${g["evil.example"]}`);
check(g["api.anthropic.com"]?.join("|") === "allowed|200 OK|1", `a request that went: ${g["api.anthropic.com"]}`);
check(g["10.43.0.10:53"]?.join("|") === "allowed|egress UDP|1", `a packet names its peer and protocol: ${g["10.43.0.10:53"]}`);
check(g["pypi.org"]?.[0] === "held for your approval", `one held for approval: ${g["pypi.org"]}`);
check(await evaluate(`[...document.querySelectorAll("#drawer-body tbody.flow-group")][0].querySelector("td").textContent`) === "pypi.org",
      "the latest first");
// The raw events, a click away.
const raw = await evaluate(`(() => { const tb = [...document.querySelectorAll("#drawer-body tbody.flow-group")].find((t) => t.textContent.includes("api.github.com"));
  return [tb.querySelector("details summary").textContent, tb.querySelectorAll(".flow-events li").length, tb.querySelector(".flow-events li").textContent]; })()`);
check(raw[0] === "The 3 events, 01:00:01 to 01:00:03" && raw[1] === 3, `its events behind a summary: ${raw[0]}`);
check(raw[2].startsWith("01:00:01") && raw[2].includes("GET") && raw[2].includes("/user") && raw[2].includes("401"), `each with its time and fields: ${raw[2]}`);

// The Activity tab: the same words, repeats in a row on one line.
await evaluate(`api = async () => ${JSON.stringify(flows.map((f) => ({time: f.time, kind: "network", text: `${f.verdict} ${f.host}`, routine: false, flow: f})))};
  showTimeline("s"); true`);
await until(async () => (await evaluate(`document.querySelectorAll("#drawer-body .timeline li").length`)) > 0, 5);
const lines = await evaluate(`[...document.querySelectorAll("#drawer-body .timeline > li")].map((li) => li.querySelector(".timeline-text").textContent)`);
check(lines.length === 5, `seven events, five lines (${lines.length})`);
check(lines.includes("api.github.com: allowed · 401 Unauthorized: authentication failed ×3"), `the three 401s on one line: ${lines[1]}`);
check(lines.includes("evil.example: denied: POLICY · not sent"), "a denial says so, apart from any outcome");
check(await evaluate(`[...document.querySelectorAll("#drawer-body .timeline > li")].some((li) => li.querySelectorAll(".timeline-raw .flow-events li").length === 3)`),
      "with the three events behind it");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

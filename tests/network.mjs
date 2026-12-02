// The Network panel fills what a flow has and says what it lacks (multigr8-dvt):
// a packet shows its peer and protocol, never blank cells.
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

await evaluate(`api = async () => [
  {time: "2026-12-02T01:00:00Z", verdict: "FORWARDED", type: "http", host: "api.anthropic.com", port: 443, method: "POST", path: "/v1/messages", status: 200},
  {time: "2026-12-02T01:00:01Z", verdict: "FORWARDED", address: "10.43.0.10", port: 53, protocol: "UDP", direction: "egress"},
  {time: "2026-12-02T01:00:02Z", verdict: "FORWARDED", address: "fe80::5e:77ff", port: 5353, protocol: "UDP", direction: "ingress"},
  {time: "2026-12-02T01:00:03Z", verdict: "FORWARDED", port: 53},
  {time: "2026-12-02T01:00:04Z", verdict: "DROPPED", type: "egress", host: "evil.example", port: 443, reason: "POLICY"}];
  showNetwork("s"); true`);
const rows = () => evaluate(`[...document.querySelectorAll("#drawer-body table.flows tbody tr")].map((tr) =>
  [...tr.children].slice(2).map((td) => td.textContent))`);
check(await until(async () => (await rows()).length === 5, 5), "five flows");
const r = await rows();
check(r[0].join("|") === "api.anthropic.com|POST /v1/messages 200|allowed", `a request: ${r[0]}`);
check(r[1].join("|") === "10.43.0.10:53|egress UDP|allowed", `a packet names its peer and protocol: ${r[1]}`);
check(r[2][0] === "[fe80::5e:77ff]:5353", `an IPv6 peer is bracketed: ${r[2][0]}`);
check(r[3].join("|") === "not recorded|port 53|allowed", `an old record says what it lacks: ${r[3]}`);
check(r[4].join("|") === "evil.example|egress port 443|POLICY", `a refusal gives its reason: ${r[4]}`);
check(r.every((cells) => cells.every((c) => c.trim())), "no blank cells");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

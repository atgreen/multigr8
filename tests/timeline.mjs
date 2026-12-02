// The timeline (docs/prd.md, Phase 3): a session's tool calls, hook reports and
// state changes, in order, from the API and in the drawer beside its terminal.
//
//   node tests/timeline.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 5, running: 5});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hook = (name, state, body = "") => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST",
  body: typeof body === "string" ? body : JSON.stringify(body),
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const name = (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.agent === "claude").name;

await hook(name, "working");
await hook(name, "doing", {tool_name: "Bash", tool_input: {command: "cargo test"}});
await hook(name, "doing", {tool_name: "Edit", tool_input: {file_path: "/home/agent/work/src/lib.rs"}});
await hook(name, "needs-input", {message: "Claude needs your permission to use WebFetch"});
await sleep(1500);
const events = await (await fetch(`${it.base}/api/sessions/${name}/timeline`)).json();
const texts = events.map((e) => `${e.kind}: ${e.text}`);
const at = (text) => texts.findIndex((t) => t.includes(text));
check(at("$ cargo test") >= 0 && at("editing src/lib.rs") > at("$ cargo test"), "tool calls, in order");
check(at("needs-input: Claude needs your permission") > at("editing src/lib.rs"), "then the hook's report");
check(at("working → needs-you") >= 0, "and the state change it caused");
check(events.every((e) => e.time && e.time <= events.at(-1).time), "each with a time, oldest first");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: `${it.base}/#${name}`});
check(await until(async () => (await evaluate(`app.panes[0]?.name`)) === name, 20), "the session's pane opens");
await evaluate(`document.querySelector('.pane [data-action="timeline"]').click(); true`);
// The pane's Activity tab (multigr8-dmy.6).
check(await until(async () => (await evaluate(`document.querySelectorAll(".pane .panel-body .timeline li").length`)) >= 4, 5),
      "Activity lists the events in the pane");
check((await evaluate(`document.querySelector(".pane .panel-body .timeline").textContent`)).includes("cargo test"),
      "with the tool calls among them");

// Routine traffic waits behind a button; a refusal shows at once (multigr8-ab7).
await evaluate(`window.realApi = api; api = async () => [
  {time: "2026-12-02T01:00:00Z", kind: "state", text: "working → failed"},
  {time: "2026-12-02T01:00:01Z", kind: "network", text: "FORWARDED api.anthropic.com", routine: true},
  {time: "2026-12-02T01:00:02Z", kind: "network", text: "FORWARDED proxy.golang.org", routine: true},
  {time: "2026-12-02T01:00:03Z", kind: "network", text: "DROPPED evil.example", routine: false}];
  showTimeline(${JSON.stringify(name)}); true`);
const shown = () => evaluate(`[...document.querySelectorAll("#drawer-body .timeline li")].map((li) => li.textContent).join("|")`);
check(await until(async () => (await shown()).includes("DROPPED evil.example"), 5) && !(await shown()).includes("FORWARDED"),
      "by default: the state change and the refusal, not the routine traffic");
check(await evaluate(`document.querySelector("#drawer-actions .timeline-routine").textContent`) === "Show routine network traffic (2)",
      "a button offers the routine traffic, counted");
await evaluate(`document.querySelector("#drawer-actions .timeline-routine").click(); true`);
check(await until(async () => (await shown()).includes("FORWARDED proxy.golang.org"), 5), "which shows it");
await evaluate(`api = window.realApi; true`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

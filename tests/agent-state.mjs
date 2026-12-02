// A session's workspace and its agent are told apart (multigr8-dmy.1): a workspace
// can be online while its agent idles, works, waits on you or is blocked, and an agent
// that has said nothing is Unknown, not Working.
//
//   node tests/agent-state.mjs
//
// A GUI on the fake API, in headless Chrome; agents report through the hook port.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const report = (name, state, body = "") => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST", body,
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const claude = (await sessions()).filter((s) => s.agent === "claude").map((s) => s.name);
check(claude.length >= 3, `claude sessions to report from (${claude.length})`);
const [quiet, done, asking] = claude;

const of = async (name) => (await sessions()).find((s) => s.name === name);
const q = await of(quiet);
check(q.workspaceState === "online", `a running session's workspace is online (${q.workspaceState})`);
check(q.agentState === "unknown", `an agent that has said nothing is unknown, not working (${q.agentState}; state ${q.state})`);

await report(done, "finished");
await report(asking, "needs-input", JSON.stringify({message: "Which branch?"}));
check(await until(async () => (await of(done))?.agentState === "idle", 10), "a finished turn: the agent is idle");
check(await until(async () => (await of(asking))?.agentState === "awaiting", 10), "a question: the agent awaits you");
check((await of(done)).workspaceState === "online", "while its workspace is still online");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(failures ? 1 : 0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
await evaluate(`select({kind: "view", key: "all"})`);
const badge = (name) => evaluate(`(() => { const b = stateBadge(app.sessions.get(${JSON.stringify(name)})); return [b.textContent, b.title]; })()`);
for (const [name, label] of [[quiet, "Unknown"], [done, "Idle"], [asking, "Awaiting you"]]) {
  await until(async () => (await badge(name))[0] === label, 10);
  const [text, title] = await badge(name);
  check(text === label, `its badge says ${label} (${text})`);
  check(/^Workspace online · agent /.test(title), `and its title says both (${title})`);
}
// A pane's header says where the workspace is.
await evaluate(`openInPane(${JSON.stringify(quiet)})`);
check(await until(async () => (await evaluate(`[...document.querySelectorAll(".pane")].some((p) => /workspace online/.test(p.querySelector(".pane-meta")?.textContent || ""))`)), 10),
      "a pane's header says the workspace is online");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

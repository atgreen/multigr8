// A row that wants you says why and for how long (multigr8-6h3), and a quiet
// shell reads Idle, not Needs you.
//
//   node tests/attention.mjs
//
// A GUI on the fake API, in headless Chrome. Needs google-chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 3, running: 3, missions: 0});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.loaded")) === true, 30), "the page loads");

const ago = (minutes) => new Date(Date.now() - minutes * 60000).toISOString();
const note = (s) => evaluate(`attentionNote(${JSON.stringify(s)})`);
check(await note({state: "needs-you", detail: "Asks which branch", since: ago(5)}) === "Asks which branch · for 5 min",
      "a question says what and how long");
check(await note({state: "needs-you", since: ago(0)}) === "Waiting for your answer · just now", "with no detail, a plain reason");
check((await note({state: "needs-you", approvals: [{host: "ghcr.io"}], since: ago(3)})) === "Wants to reach ghcr.io · for 3 min",
      "an approval names the host");
check((await note({state: "stuck", lastLine: "npm test", since: ago(12)})) === "No change for 12 min · last: npm test",
      "stuck says since when and the last line");
check((await note({state: "idle", since: ago(2)})).startsWith("Quiet for 2 min"), "a quiet shell is quiet, not waiting");
check(await note({state: "failed", detail: "Agent exited · 137", phase: "Running", since: ago(4)}) ===
      "Agent exited · 137 · for 4 min · workspace open", "an exited agent says its code, and that its workspace is open");
check(await note({state: "failed", detail: "Agent exited · 137", phase: "Failed", since: ago(4)}) ===
      "Agent exited · 137 · for 4 min", "with its Pod gone, no workspace is claimed");
check(await note({state: "finished", agent: "claude", detail: "Wrote life.c and smoke-tested it.\nMore.", since: ago(1)}) ===
      "Turn complete · Wrote life.c and smoke-tested it. · for 1 min", "a finished turn says what came of it");
check(await note({state: "finished", agent: "codex", detail: "finished its turn", since: ago(0)}) === "Turn complete · just now",
      "with nothing said, just that the turn is done");
check(await note({state: "working", since: ago(2)}) === null, "a working row has no attention note");
check(await evaluate(`stateLabels.idle`) === "Idle", "Idle has its label");
check(await evaluate(`needsYou({state: "idle"})`) === false, "an idle shell stays out of the inbox");

// One resolver says the kind and the next action (multigr8-6h3).
const resolved = (s) => evaluate(`(() => { const a = attention(${JSON.stringify(s)}); return a && [a.kind, a.actions.map((x) => x.label).join(",")]; })()`);
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);
check(eq(await resolved({state: "needs-you", approvals: [{host: "pypi.org"}], since: ago(1)}), ["permission", "Allow pypi.org,Allow pypi.org everywhere,Refuse pypi.org"]),
      "an approval: permission, Allow first");
check(eq(await resolved({state: "needs-you", detail: "Which branch?", since: ago(1)}), ["question", "Answer"]), "a question: Answer");
check(eq(await resolved({state: "stuck", since: ago(1)}), ["stuck", "Nudge,Restart"]), "stuck: Nudge");
check(eq(await resolved({state: "failed", detail: "Agent exited · 1", since: ago(1)}), ["failed", "Restart"]), "failed: Restart");
check(eq(await resolved({state: "finished", agent: "claude", since: ago(1)}), ["finished", "Review"]), "a finished turn: Review");
check(eq(await resolved({state: "idle", since: ago(1)}), ["idle", ""]), "idle: nothing to do");
// A refused login is its own kind, whatever state it left the session in.
for (const state of ["needs-you", "stuck", "failed"]) {
  check(eq(await resolved({state, agent: "claude", detail: "OAuth token revoked · Please run /login", since: ago(2)}), ["login", "Log in again,Restart"]),
        `a refused login, ${state}: Log in again`);
}
check(eq(await resolved({state: "stuck", agent: "claude", lastLine: "OAuth token has expired", since: ago(2)}), ["login", "Log in again,Restart"]),
      "seen on its screen too");
check((await note({state: "needs-you", agent: "claude", detail: "OAuth token revoked · Please run /login", since: ago(2)})) ===
      "Its login was refused: OAuth token revoked · Please run /login · for 2 min", "and its row says so");
check(eq(await resolved({state: "needs-you", agent: "bash", detail: "please run /login", since: ago(2)}), ["question", "Answer"]),
      "a shell's output is not an agent's login");

// The row carries its next action; clicking it acts, not opens.
const name = (await (await fetch(`${it.base}/api/sessions`)).json())[0].name;
await evaluate(`(() => {
  const s = app.sessions.get(${JSON.stringify(name)});
  app.sessions.set(s.name, {...s, state: "stuck", since: ${JSON.stringify(ago(9))}, lastLine: "make test"});
  app.selection = {kind: "view", key: "all"}; rail.order = null; renderRail();
})()`);
const rowAction = () => evaluate(`document.querySelector('li[data-name="${name}"] .row-action')?.textContent ?? null`);
check(await until(async () => (await rowAction()) === "Nudge", 10), `a stuck row offers Nudge (${await rowAction()})`);
await evaluate(`document.querySelector('li[data-name="${name}"] .row-action').click()`);
check(await until(async () => it.fake.execs().some((e) => e.pod === name && e.command.includes("Enter")), 10),
      "clicking it nudges the session");
check(await evaluate(`!app.panes.some((p) => p.name === ${JSON.stringify(name)})`), "without opening its pane");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

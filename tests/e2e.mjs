// End-to-end test of a running multigr8 GUI against a real cluster.
//
//   node tests/e2e.mjs [http://127.0.0.1:8080]
//
// Creates a bash session on a public repository, waits for it to run, types
// into its terminal over the WebSocket (checking resize reaches tmux), reports
// hook states, reviews the diff, stops and starts it on the same workspace,
// and deletes it. Needs MULTIGR8_DATA's secret file (or MULTIGR8_SECRET) to
// sign hook calls, as a session's Pod would.
import crypto from "node:crypto";
import fs from "node:fs";

const base = process.argv[2] || "http://127.0.0.1:8080";
const origin = new URL(base).origin;
const secret = process.env.MULTIGR8_SECRET ||
  fs.readFileSync(`${process.env.MULTIGR8_DATA || ".dev-data"}/secret`, "utf8");
const repo = process.env.E2E_REPO || "https://github.com/atgreen/gr8";
let failures = 0;

function check(ok, what) {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures++;
}

async function call(method, path, body, headers = {}) {
  const response = await fetch(base + path, {
    method,
    headers: {Origin: origin, ...(body ? {"Content-Type": "application/json"} : {}), ...headers},
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await response.text();
  let data = null;
  try { data = text ? JSON.parse(text) : null; } catch { data = text; }
  return {status: response.status, data};
}

async function session(name) {
  const {data} = await call("GET", "/api/sessions");
  return data.find((s) => s.name === name);
}

async function waitFor(name, predicate, what, seconds = 180) {
  for (let i = 0; i < seconds; i++) {
    const s = await session(name);
    if (predicate(s)) { check(true, what); return s; }
    await new Promise((r) => setTimeout(r, 1000));
  }
  check(false, `${what} (timed out; last: ${JSON.stringify(await session(name))})`);
  return null;
}

function hookToken(name) {
  return crypto.createHmac("sha256", secret.trim()).update(`hook:${name}`).digest("base64url");
}

function terminal(name, {cols = 100, rows = 30} = {}) {
  const url = `${base.replace(/^http/, "ws")}/ws/sessions/${name}/terminal`;
  const ws = new WebSocket(url, {headers: {Origin: origin}});
  ws.binaryType = "arraybuffer";
  let output = "";
  const waiters = [];
  ws.onmessage = (event) => {
    output += typeof event.data === "string" ? event.data : Buffer.from(event.data).toString("utf8");
    for (const w of [...waiters]) if (output.includes(w.text)) { waiters.splice(waiters.indexOf(w), 1); w.resolve(true); }
  };
  const opened = new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = reject; });
  return {
    ws,
    async open() { await opened; ws.send(JSON.stringify({type: "resize", cols, rows})); },
    type(text) { ws.send(new TextEncoder().encode(text)); },
    expect(text, ms = 15000) {
      if (output.includes(text)) return Promise.resolve(true);
      return new Promise((resolve) => {
        const w = {text, resolve};
        waiters.push(w);
        setTimeout(() => { if (waiters.includes(w)) { waiters.splice(waiters.indexOf(w), 1); resolve(false); } }, ms);
      });
    },
    get output() { return output; },
    close() { ws.close(); },
  };
}

// Requests from elsewhere are refused.
{
  const response = await fetch(base + "/api/sessions", {method: "POST", body: "{}", headers: {"Content-Type": "application/json"}});
  check(response.status === 403, "a POST without the GUI's Origin is refused");
  const evil = await fetch(base + "/api/sessions", {method: "POST", body: "{}", headers: {Origin: "https://evil.example"}});
  check(evil.status === 403, "a POST from another origin is refused");
  const bad = await call("POST", "/api/sessions", {agent: "bash", repo: "file:///etc"});
  check(bad.status === 400, "a non-https repository is refused");
  const badBranch = await call("POST", "/api/sessions", {agent: "bash", branch: "../x"});
  check(badBranch.status === 400, "a bad branch name is refused");
}

const created = await call("POST", "/api/sessions", {
  agent: "bash", repo, branch: "multigr8/e2e", title: "End to end", prompt: "",
});
check(created.status === 201, `create a session (${JSON.stringify(created.data)})`);
const name = created.data.name;

// Events announce it.
const events = await fetch(base + "/api/events");
const reader = events.body.getReader();
const first = new TextDecoder().decode((await reader.read()).value);
check(first.startsWith("event: sessions"), "the event stream starts with the session list");
reader.cancel();

await waitFor(name, (s) => s && s.phase === "Running" && s.state !== "starting", "the session runs");

// The terminal: resize reaches tmux, keys reach bash.
let t = terminal(name);
await t.open();
await new Promise((r) => setTimeout(r, 500));
t.type("stty size; git branch --show-current; echo e2e-file > ~/work/E2E; echo typed-$((6*7))\r");
check(await t.expect("typed-42"), "keys typed in the browser reach the agent's shell");
check(await t.expect("29 100"), "the browser's size reaches the tmux pane (29 rows + status line)");
check(t.output.includes("multigr8/e2e"), "the clone is on the new branch");
t.close();

// A second viewer sees the same screen (tmux keeps it).
t = terminal(name, {cols: 80, rows: 24});
await t.open();
check(await t.expect("typed-42"), "a second attach redraws the earlier output");
t.close();

// Hooks.
{
  const forged = await fetch(`${base}/hook/${name}?state=finished`, {method: "POST", headers: {Authorization: "Bearer nope"}});
  check(forged.status === 403, "a hook with the wrong token is refused");
  const other = await fetch(`${base}/hook/${name}?state=finished`, {method: "POST", headers: {Authorization: `Bearer ${hookToken("s-other")}`}});
  check(other.status === 403, "another session's token is refused");
  const ok = await fetch(`${base}/hook/${name}?state=needs-input`, {
    method: "POST", headers: {Authorization: `Bearer ${hookToken(name)}`},
    body: JSON.stringify({message: "Claude needs your permission to use Bash"}),
  });
  check(ok.status === 204, "the session's own hook is accepted");
  // bash has no hooks, so its state comes from tmux activity; the hook is still
  // recorded on the Pod for agents that do have them.
}

// Review sees the change.
{
  const review = await call("GET", `/api/sessions/${name}/review`);
  check(review.status === 200 && review.data.branch === "multigr8/e2e", "review names the branch");
  check(review.status === 200 && (review.data.untracked || "").includes("E2E"), "review lists the new file");
}

// Push reports git's own failure: this session has no git credential.
{
  const push = await call("POST", `/api/sessions/${name}/push`);
  check(push.status === 200 && push.data.ok === false && push.data.output.length > 0,
        `push without a credential fails with git's message (${(push.data.output || "").split("\n")[0]})`);
}

// Stop keeps the workspace; start resumes on it.
check((await call("POST", `/api/sessions/${name}/stop`)).status === 200, "stop");
await waitFor(name, (s) => s && s.state === "stopped" && !s.phase, "the session stops and its Pod goes");
check((await call("POST", `/api/sessions/${name}/start`)).status === 200, "start");
await waitFor(name, (s) => s && s.phase === "Running" && s.state !== "starting", "the session runs again");
t = terminal(name);
await t.open();
await new Promise((r) => setTimeout(r, 500));
t.type("cat ~/work/E2E; echo again-$((2*3))\r");
check(await t.expect("again-6"), "the restarted session takes keys");
check(t.output.includes("e2e-file"), "the workspace survived the stop");
t.close();

// History is empty without gr8s egress, but the route works.
check((await call("GET", `/api/sessions/${name}/history`)).status === 200, "network history answers");

check((await call("DELETE", `/api/sessions/${name}`)).status === 200, "delete");
for (let i = 0; i < 60 && (await session(name)); i++) await new Promise((r) => setTimeout(r, 1000));
check(!(await session(name)), "the session is gone");
check((await call("POST", `/api/sessions/${name}/stop`)).status === 404, "a deleted session is not found");

console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

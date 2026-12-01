// Load test: the GUI against a fake API holding many sessions, measured against
// the PRD's scale targets (docs/prd.md, "Scale targets"). Needs no cluster.
//
//   node tests/scale.mjs [--sessions 1000] [--running 100] [--seconds 30] [--rate 20]
//
// Starts tests/fake-kube.mjs and a GUI from source against it, changes session
// states through the real hook endpoint, and reports for each target what it
// measured and PASS or FAIL. Exits non-zero on any FAIL. The rail's render
// time needs google-chrome; without it that line is SKIP.
import crypto from "node:crypto";
import {spawn} from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import {fileURLToPath} from "node:url";
import {startFakeKube} from "./fake-kube.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const arg = (flag, fallback) => {
  const i = process.argv.indexOf(flag);
  return i > 0 ? Number(process.argv[i + 1]) : fallback;
};
const SESSIONS = arg("--sessions", 1000);
const RUNNING = Math.min(arg("--running", 100), SESSIONS);
const SECONDS = arg("--seconds", 30);
const RATE = arg("--rate", 20);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function freePort() {
  return new Promise((resolve) => {
    const server = net.createServer().listen(0, "127.0.0.1", () => {
      const {port} = server.address();
      server.close(() => resolve(port));
    });
  });
}

async function until(test, seconds) {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(250)) {
    try { if (await test()) return true; } catch {}
  }
  return false;
}

function rssMiB(pid) {
  const status = fs.readFileSync(`/proc/${pid}/status`, "utf8");
  return Number(/VmRSS:\s+(\d+)/.exec(status)[1]) / 1024;
}

// --- The fake API and a GUI on it ---

const fake = await startFakeKube({sessions: SESSIONS, running: RUNNING});
const work = fs.mkdtempSync(path.join(os.tmpdir(), "multigr8-scale-"));
const kubeconfig = path.join(work, "kubeconfig");
fs.writeFileSync(kubeconfig, JSON.stringify({
  apiVersion: "v1", kind: "Config", "current-context": "fake",
  clusters: [{name: "fake", cluster: {server: fake.url}}],
  users: [{name: "fake", user: {token: "fake"}}],
  contexts: [{name: "fake", context: {cluster: "fake", user: "fake", namespace: fake.namespace}}],
}));
const port = await freePort();
const hookPort = await freePort();
const base = `http://127.0.0.1:${port}`;
const hooks = `http://127.0.0.1:${hookPort}`;
const gui = spawn(path.join(root, "scripts/lisp"),
  ["--eval", "(require :asdf)", "--eval", "(asdf:load-system :multigr8)", "--eval", "(multigr8:main)"],
  {env: {...process.env, KUBECONFIG: kubeconfig, MULTIGR8_NO_LOGIN: "1", MULTIGR8_ADDRESS: "127.0.0.1",
         MULTIGR8_PORT: String(port), MULTIGR8_HOOK_PORT: String(hookPort), MULTIGR8_EGRESS: "none",
         // As an install has: sessions can reach the GUI, so it polls none of them.
         MULTIGR8_HOOK_URL: `http://127.0.0.1:${hookPort}`,
         MULTIGR8_NAMESPACE: fake.namespace, MULTIGR8_DATA: path.join(work, "data")},
   stdio: ["ignore", "pipe", "pipe"]});
let guiLog = "";
const warnings = [];
for (const stream of [gui.stdout, gui.stderr]) {
  stream.on("data", (d) => {
    guiLog = (guiLog + d).slice(-4000);
    for (const line of String(d).split("\n")) if (/ warn /.test(line)) warnings.push(line);
  });
}
let chrome = null;
const cleanup = () => {
  gui.kill();
  chrome?.kill();
  fake.close();
  fs.rmSync(work, {recursive: true, force: true});
};
process.on("exit", cleanup);

const results = [];
function report(measure, target, value, pass) {
  results.push({measure, target, value, verdict: pass === null ? "SKIP" : pass ? "PASS" : "FAIL"});
}

const started = Date.now();
const loaded = await until(async () => {
  const response = await fetch(`${base}/api/sessions`);
  return response.ok && (await response.json()).length === SESSIONS;
}, 600);
if (!loaded) {
  console.error(`the GUI never listed ${SESSIONS} sessions; its log ends:\n${guiLog}`);
  process.exit(1);
}
console.log(`GUI up with ${SESSIONS} sessions (${RUNNING} running) in ${((Date.now() - started) / 1000).toFixed(1)} s`);
report("Sessions known", `${SESSIONS}`, `${SESSIONS} listed`, true);

// --- State changes, hook to event stream ---

const secret = fs.readFileSync(path.join(work, "data", "secret"), "utf8").trim();
const token = (name) => crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url");
const pending = new Map();   // "name state" -> time sent
const lags = [];
const events = await fetch(`${base}/api/events`);
(async () => {
  const reader = events.body.getReader();
  let buffer = "";
  for (;;) {
    const {value, done} = await reader.read().catch(() => ({done: true}));
    if (done) return;
    buffer += new TextDecoder().decode(value);
    let end;
    while ((end = buffer.indexOf("\n\n")) >= 0) {
      const block = buffer.slice(0, end);
      buffer = buffer.slice(end + 2);
      if (!block.startsWith("event: session")) continue;
      const session = JSON.parse(block.split("\ndata: ")[1]);
      const key = `${session.name} ${session.state}`;
      if (pending.has(key)) { lags.push(Date.now() - pending.get(key)); pending.delete(key); }
    }
  }
})();

// Only agents with hooks report states; bash sessions stay on the silence fallback.
const names = fake.running().filter((s) => s.agent === "claude").map((s) => s.name);
const hookStates = {"working": "working", "needs-input": "needs-you", "finished": "finished"};
const current = new Map(names.map((n) => [n, "working"]));
const before = fake.stats();
const total = SECONDS * RATE;
let sent = 0;
const t0 = Date.now();
for (let i = 0; i < total; i++) {
  const name = names[Math.floor(Math.random() * names.length)];
  const next = Object.keys(hookStates).filter((s) => s !== current.get(name))[Math.floor(Math.random() * 2)];
  current.set(name, next);
  pending.set(`${name} ${hookStates[next]}`, Date.now());
  fetch(`${hooks}/hook/${name}?state=${next}`, {method: "POST", body: "",
    headers: {Authorization: `Bearer ${token(name)}`, "Content-Type": "application/json"}}).catch(() => {});
  sent++;
  const due = t0 + ((i + 1) * 1000) / RATE;
  if (due > Date.now()) await sleep(due - Date.now());
}
await until(() => pending.size === 0, 10);
// Then a quiet spell: no changes for 40 s, longer than any read timeout a watch
// should have, and long enough for two housekeeping passes (every 20 s).
const quietFrom = warnings.length;
await sleep(40000);
const after = fake.stats();
const window = (Date.now() - t0) / 1000;

const dropped = warnings.slice(quietFrom).filter((w) => w.includes(" watch "));
report("Watches through 40 s of quiet", "stay open, no relist", dropped.length ? `${dropped.length} dropped` : "stayed open",
       dropped.length === 0 && ["pods", "persistentvolumeclaims"].every((r) => after[`list ${r}`] === before[`list ${r}`]));

lags.sort((a, b) => a - b);
const missed = pending.size;
const p = (q) => lags.length ? lags[Math.min(lags.length - 1, Math.floor(q * lags.length))] : NaN;
report("State change to screen", "under 2 s",
       `${sent} changes at ${RATE}/s: p50 ${p(0.5)} ms, p95 ${p(0.95)} ms, max ${lags.at(-1)} ms, ${missed} missed`,
       missed === 0 && lags.at(-1) < 2000);

// Steady state: watches stay open; anything else per second is polling. The
// hooks' own Pod patches (one per change) are expected.
const polling = {};
for (const [kind, n] of Object.entries(after)) {
  const delta = n - (before[kind] || 0);
  if (delta > 0 && !kind.startsWith("watch ") && kind !== "patch pods") polling[kind] = delta;
}
const pollingTotal = Object.values(polling).reduce((a, b) => a + b, 0);
report("API load at steady state", "watches only, no per-session polling",
       pollingTotal ? `${pollingTotal} other calls in ${window.toFixed(0)} s: ${JSON.stringify(polling)}` : "watches only",
       pollingTotal === 0);

const rss = rssMiB(gui.pid);
report(`GUI memory with ${RUNNING} running`, "under 512 MiB RSS", `${rss.toFixed(0)} MiB`, RUNNING >= 100 ? rss < 512 : null);

// --- The rail, in a real browser ---

async function railRender() {
  const binary = ["google-chrome", "chromium", "chromium-browser"].find((b) =>
    process.env.PATH.split(":").some((d) => fs.existsSync(path.join(d, b))));
  if (!binary) return null;
  const debugPort = await freePort();
  chrome = spawn(binary, ["--headless=new", `--remote-debugging-port=${debugPort}`,
    `--user-data-dir=${path.join(work, "chrome")}`, "--window-size=1400,900", "about:blank"], {stdio: "ignore"});
  let targets;
  await until(async () => (targets = await (await fetch(`http://127.0.0.1:${debugPort}/json`)).json()), 20);
  const ws = new WebSocket(targets.find((t) => t.type === "page").webSocketDebuggerUrl);
  await new Promise((r) => { ws.onopen = r; });
  let id = 0;
  const waiting = new Map();
  ws.onmessage = (e) => {
    const m = JSON.parse(e.data);
    if (waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); }
  };
  const cdp = (method, params = {}) => new Promise((r) => {
    waiting.set(++id, r);
    ws.send(JSON.stringify({id, method, params}));
  });
  const evaluate = async (expression) =>
    (await cdp("Runtime.evaluate", {expression, awaitPromise: true, returnByValue: true})).result.result.value;
  await cdp("Page.navigate", {url: base + "/"});
  await until(async () => (await evaluate("app.sessions.size")) >= SESSIONS, 60);
  // An update as an event makes one: a session changes state, then the rail
  // renders and the page lays out. The first render (no rows yet) counts too.
  const times = await evaluate(`(() => {
    const time = (f) => { const t = performance.now(); f(); document.body.offsetHeight; return performance.now() - t; };
    for (const row of rail.rows.values()) row.element.remove();
    rail.rows.clear();
    const times = [time(renderRail)];
    const names = [...app.sessions.keys()];
    for (let i = 0; i < 19; i++) {
      const name = names[Math.floor(Math.random() * names.length)];
      const session = app.sessions.get(name);
      app.sessions.set(name, {...session, state: session.state === "working" ? "needs-you" : "working"});
      times.push(time(renderRail));
    }
    return times.sort((a, b) => a - b);
  })()`);
  ws.close();
  return times;
}

const times = await railRender().catch((e) => { console.error(`rail: ${e.message}`); return null; });
report(`Rail render, ${SESSIONS} sessions`, "under 16 ms per update",
       times ? `median ${times[10].toFixed(1)} ms, max ${times.at(-1).toFixed(1)} ms` : "no browser",
       times ? times[10] < 16 : null);

report("Open WebSocket terminals", "only those on screen, at most 4 warm", "not measured here (multigr8-20k.4)", null);
report("Thumbnails", "pushed, at most 1/s per session", "not built yet (Phase 3)", null);

// --- Report ---

const width = (key) => Math.max(...results.map((r) => r[key].length), key.length);
const [m, t] = [width("measure"), width("target")];
console.log(`\n${"measure".padEnd(m)}  ${"target".padEnd(t)}  verdict  value`);
for (const r of results) console.log(`${r.measure.padEnd(m)}  ${r.target.padEnd(t)}  ${r.verdict.padEnd(7)}  ${r.value}`);
const failed = results.filter((r) => r.verdict === "FAIL").length;
if (warnings.length) console.log(`\nthe GUI warned ${warnings.length} time(s); the first:\n${warnings.slice(0, 5).join("\n")}`);
console.log(failed ? `\n${failed} target(s) missed` : "\nevery measured target met");
process.exit(failed ? 1 : 0);

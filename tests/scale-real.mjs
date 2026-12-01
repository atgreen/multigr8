// The load test on a real cluster (tests/scale.mjs --real): N bash sessions for
// M minutes, in a namespace of their own, with tiny requests.
//
//   node tests/scale.mjs --real [--sessions 100] [--minutes 30] [--namespace multigr8-scale]
//
// Uses the current kubeconfig, which must be able to make the namespace, and the
// development toolkit (no agent image). The GUI runs here, on the loopback, so
// sessions can't reach its hooks and it asks tmux for activity, as a dev GUI does.
// Every 20 s it types into one session in ten, at random; every minute it checks each
// session's state against what that typing implies (working within 60-85 s of
// input, needs-you after 100 s of quiet), and that the event stream agrees with
// the API on every state that held for a minute. Then it deletes everything.
import {execFileSync, spawn} from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import {fileURLToPath} from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const arg = (flag, fallback) => {
  const i = process.argv.indexOf(flag);
  return i > 0 ? process.argv[i + 1] : fallback;
};
const SESSIONS = Number(arg("--sessions", 100));
const MINUTES = Number(arg("--minutes", 30));
const NAMESPACE = arg("--namespace", "multigr8-scale");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (text) => console.log(`${new Date().toISOString().slice(11, 19)} ${text}`);
const kubectl = (...args) => execFileSync("kubectl", args, {encoding: "utf8", stdio: ["pipe", "pipe", "pipe"]});

async function freePort() {
  return new Promise((resolve) => {
    const server = net.createServer().listen(0, "127.0.0.1", () => {
      const {port} = server.address();
      server.close(() => resolve(port));
    });
  });
}

async function pool(items, size, f) {
  const queue = [...items];
  await Promise.all(Array.from({length: size}, async () => {
    while (queue.length) await f(queue.shift());
  }));
}

// --- The namespace, the toolkit, the GUI ---

try { kubectl("get", "namespace", NAMESPACE); log(`namespace ${NAMESPACE} exists; using it`); }
catch { kubectl("create", "namespace", NAMESPACE); log(`made namespace ${NAMESPACE}`); }
const work = fs.mkdtempSync(path.join(os.tmpdir(), "multigr8-scale-real-"));
execFileSync(path.join(root, "scripts/dev-toolkit.sh"), [path.join(work, "toolkit.txz")], {stdio: "ignore"});
// The ConfigMap's YAML is over a megabyte: piped, not buffered here.
execFileSync("sh", ["-c", 'kubectl -n "$1" create configmap multigr8-toolkit --from-file=toolkit.txz="$2" ' +
                          '--dry-run=client -o yaml | kubectl -n "$1" apply --server-side -f -',
                    "sh", NAMESPACE, path.join(work, "toolkit.txz")], {stdio: ["ignore", "ignore", "inherit"]});

const port = await freePort();
const base = `http://127.0.0.1:${port}`;
const gui = spawn(path.join(root, "scripts/lisp"),
  ["--eval", "(require :asdf)", "--eval", "(asdf:load-system :multigr8)", "--eval", "(multigr8:main)"],
  {env: {...process.env, MULTIGR8_NO_LOGIN: "1", MULTIGR8_ADDRESS: "127.0.0.1", MULTIGR8_PORT: String(port),
         MULTIGR8_EGRESS: "none", MULTIGR8_NAMESPACE: NAMESPACE, MULTIGR8_TOOLKIT: "multigr8-toolkit",
         MULTIGR8_DATA: path.join(work, "data"), MULTIGR8_STORAGE: "64Mi",
         MULTIGR8_CPU_REQUEST: "10m", MULTIGR8_MEMORY_REQUEST: "16Mi",
         MULTIGR8_CPU_LIMIT: "200m", MULTIGR8_MEMORY_LIMIT: "128Mi"},
   stdio: ["ignore", "pipe", "pipe"]});
const warnings = [];
for (const stream of [gui.stdout, gui.stderr]) {
  stream.on("data", (d) => { for (const line of String(d).split("\n")) if (/ warn /.test(line)) warnings.push(line); });
}
for (let i = 0; i < 120; i++) {
  try { if ((await fetch(`${base}/healthz`)).ok) break; } catch {}
  await sleep(1000);
}
const call = async (method, p, body) => {
  const response = await fetch(base + p, {method, body: body && JSON.stringify(body),
    headers: {Origin: base, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await response.text();
  return {status: response.status, data: text ? JSON.parse(text) : null};
};
const list = async () => new Map((await call("GET", "/api/sessions")).data.map((s) => [s.name, s]));

const names = [];
let cleaning = null;
function cleanup() {
  cleaning ||= removeEverything();
  return cleaning;
}
async function removeEverything() {
  log(`deleting ${names.length} sessions`);
  await pool(names, 10, async (name) => { await call("DELETE", `/api/sessions/${name}`).catch(() => {}); });
  // A struggling control plane refuses or times out; keep asking, then give up
  // and say what is left, but always stop the GUI.
  let left = "unknown";
  for (let i = 0; i < 60; i++) {
    try {
      left = kubectl("-n", NAMESPACE, "get", "pods", "-o", "name", "--request-timeout=20s").trim();
      if (!left) break;
    } catch (e) { left = `unknown (${String(e.stderr || e.message).trim().split("\n")[0]})`; }
    await sleep(5000);
  }
  gui.kill();
  let deleted = false;
  try { kubectl("delete", "namespace", NAMESPACE, "--wait=false", "--request-timeout=20s"); deleted = true; } catch {}
  fs.rmSync(work, {recursive: true, force: true});
  log(deleted ? `deleted namespace ${NAMESPACE}` :
      `could not delete namespace ${NAMESPACE}; still there: ${left || "no Pods"}. Run: kubectl delete namespace ${NAMESPACE}`);
}
process.on("SIGINT", async () => { await cleanup(); process.exit(130); });

// --- The event stream, kept as a browser would ---

const streamed = new Map();
let streamOpen = true;
(async () => {
  const events = await fetch(`${base}/api/events`);
  const reader = events.body.getReader();
  let buffer = "";
  for (;;) {
    const {value, done} = await reader.read().catch(() => ({done: true}));
    if (done) { streamOpen = false; return; }
    buffer += new TextDecoder().decode(value);
    let end;
    while ((end = buffer.indexOf("\n\n")) >= 0) {
      const block = buffer.slice(0, end);
      buffer = buffer.slice(end + 2);
      const [head, data] = [block.split("\n")[0], block.split("\ndata: ")[1]];
      if (head === "event: sessions") for (const s of JSON.parse(data)) streamed.set(s.name, s.state);
      else if (head === "event: session") { const s = JSON.parse(data); streamed.set(s.name, s.state); }
      else if (head === "event: removed") streamed.delete(JSON.parse(data).name);
    }
  }
})();

// --- Sessions ---

const t0 = Date.now();
await pool(Array.from({length: SESSIONS}, (_, i) => i), 10, async (i) => {
  const {status, data} = await call("POST", "/api/sessions", {agent: "bash", title: `scale ${i}`, prompt: ""});
  if (status === 201) names.push(data.name);
  else log(`create ${i}: ${status} ${JSON.stringify(data)}`);
});
log(`created ${names.length} sessions in ${((Date.now() - t0) / 1000).toFixed(0)} s`);
let running = 0;
for (const end = Date.now() + 20 * 60 * 1000; Date.now() < end; await sleep(10000)) {
  const sessions = await list();
  running = names.filter((n) => sessions.get(n)?.phase === "Running").length;
  if (running === names.length) break;
}
const allRunning = (Date.now() - t0) / 1000;
log(`${running} of ${names.length} running after ${allRunning.toFixed(0)} s`);
if (running < names.length) {
  log("not every session ran; stopping");
  await cleanup();
  process.exit(1);
}

// --- Drive and check ---

async function type(name, text) {
  const ws = new WebSocket(`${base.replace("http", "ws")}/ws/sessions/${name}/terminal`, {headers: {Origin: base}});
  try {
    await new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = reject; setTimeout(reject, 10000); });
    ws.send(JSON.stringify({type: "resize", cols: 100, rows: 30}));
    await sleep(500);
    ws.send(new TextEncoder().encode(text));
    await sleep(500);
    return true;
  } catch { return false; } finally { ws.close(); }
}

const driveStart = Date.now();
// Untouched sessions last had output when they started, before driveStart.
const lastInput = new Map(names.map((n) => [n, driveStart]));
const typedInto = new Set();
let typed = 0, typeFailures = 0;
const end = driveStart + MINUTES * 60 * 1000;
const driver = (async () => {
  while (Date.now() < end) {
    const picks = [...names].sort(() => Math.random() - 0.5).slice(0, Math.max(1, Math.round(names.length / 10)));
    await Promise.all(picks.map(async (name) => {
      if (await type(name, "echo tick\r")) { lastInput.set(name, Date.now()); typedInto.add(name); typed++; }
      else typeFailures++;
    }));
    await sleep(20000);
  }
})();

let checks = 0, expectations = 0, wrong = 0, missedEvents = 0, rssMax = 0;
const wrongExamples = [];
let previous = new Map();
while (Date.now() < end) {
  await sleep(60000);
  const sessions = await list();
  const now = Date.now();
  checks++;
  for (const name of names) {
    const state = sessions.get(name)?.state;
    const quiet = (now - lastInput.get(name)) / 1000;
    // Working only for input we know of; quiet since the start may be longer.
    const want = quiet >= 60 && quiet <= 85 && typedInto.has(name) ? "working" : quiet >= 100 ? "needs-you" : null;
    if (want) {
      expectations++;
      if (state !== want) {
        wrong++;
        if (wrongExamples.length < 5) {
          wrongExamples.push(`${name}: ${state}, ${quiet.toFixed(0)} s after ${typedInto.has(name) ? "input" : "the start"}`);
        }
      }
    }
    if (previous.get(name) === state && streamed.get(name) !== state) missedEvents++;
  }
  previous = new Map(names.map((n) => [n, sessions.get(n)?.state]));
  const rss = Number(/VmRSS:\s+(\d+)/.exec(fs.readFileSync(`/proc/${gui.pid}/status`, "utf8"))[1]) / 1024;
  rssMax = Math.max(rssMax, rss);
  const counts = {};
  for (const name of names) counts[sessions.get(name)?.state] = (counts[sessions.get(name)?.state] || 0) + 1;
  log(`check ${checks}: ${JSON.stringify(counts)}; ${wrong} wrong of ${expectations} so far, ${missedEvents} missed events, RSS ${rss.toFixed(0)} MiB`);
}
await driver;

const restarts = kubectl("-n", NAMESPACE, "get", "pods", "-o",
                         "jsonpath={range .items[*]}{.status.containerStatuses[0].restartCount}{\"\\n\"}{end}")
  .split("\n").filter(Boolean).reduce((a, b) => a + Number(b), 0);
await cleanup();

const results = [
  ["Sessions running", `${SESSIONS}`, `${running} after ${allRunning.toFixed(0)} s`, running === SESSIONS],
  ["States match input", "no wrong state", `${wrong} wrong of ${expectations} in ${checks} checks` +
     (wrongExamples.length ? ` (${wrongExamples.join("; ")})` : ""), wrong === 0],
  ["Event stream", "no missed state change", `${missedEvents} missed${streamOpen ? "" : ", stream closed"}`, missedEvents === 0 && streamOpen],
  ["Typing", "reaches every session", `${typed} typed, ${typeFailures} failed`, typeFailures === 0],
  ["Pods", "no restarts", `${restarts} restarts`, restarts === 0],
  [`GUI memory with ${SESSIONS} running`, "under 512 MiB RSS", `max ${rssMax.toFixed(0)} MiB`, rssMax < 512],
];
console.log(`\nmeasure  target  verdict  value`);
for (const [measure, target, value, pass] of results) console.log(`${measure}  |  ${target}  |  ${pass ? "PASS" : "FAIL"}  |  ${value}`);
if (warnings.length) console.log(`\nthe GUI warned ${warnings.length} time(s); the first:\n${warnings.slice(0, 5).join("\n")}`);
const failed = results.filter((r) => !r[3]).length;
console.log(failed ? `\n${failed} target(s) missed` : "\nevery target met");
process.exit(failed ? 1 : 0);

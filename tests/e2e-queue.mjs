// End-to-end test of queued, scheduled and sized sessions, against a GUI run
// with MULTIGR8_MAX_RUNNING=2 and a size class "pinned" whose nodeSelector
// names one node (E2E_PINNED_NODE). One other session may already be running.
//
//   node tests/e2e-queue.mjs [http://127.0.0.1:8080]
const base = process.argv[2] || "http://127.0.0.1:8080";
const origin = new URL(base).origin;
const pinnedNode = process.env.E2E_PINNED_NODE || "gr8s2";
let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function call(method, path, body) {
  const response = await fetch(base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: origin, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await response.text();
  return {status: response.status, data: text ? JSON.parse(text) : null};
}
const sessions = async () => (await call("GET", "/api/sessions")).data;
const session = async (name) => (await sessions()).find((s) => s.name === name);
async function waitFor(name, predicate, what, seconds = 180) {
  for (let i = 0; i < seconds; i++) {
    const s = await session(name);
    if (predicate(s)) { check(true, what); return s; }
    await sleep(1000);
  }
  check(false, `${what} (last: ${JSON.stringify(await session(name))})`);
}

const running = (await sessions()).filter((s) => !["queued", "stopped", "failed"].includes(s.state)).length;
check(running <= 1, `at most one session already runs (${running})`);

const a = (await call("POST", "/api/sessions", {agent: "bash", title: "Queue A", size: "pinned"})).data.name;
await waitFor(a, (s) => s?.phase === "Running", "A, of the pinned size, runs");
check((await session(a)).node === pinnedNode, `A runs on the pinned node ${pinnedNode}`);

let b = null;
if (running === 0) {
  // Fill the second slot so the next one has to wait.
  b = (await call("POST", "/api/sessions", {agent: "bash", title: "Queue B"})).data.name;
  await waitFor(b, (s) => s?.phase === "Running", "B runs in the second slot");
}
const c = (await call("POST", "/api/sessions", {agent: "bash", title: "Queue C"})).data.name;
const queued = await session(c);
check(queued?.state === "queued" && !queued.phase, "C waits in the queue: two already run");
check((queued?.detail || "").includes("free slot"), `C says why (${queued?.detail})`);

const startAt = new Date(Date.now() + 3600e3).toISOString().replace(/\.\d+Z$/, "Z");
const d = (await call("POST", "/api/sessions", {agent: "bash", title: "Queue D", startAt})).data.name;
const scheduled = await session(d);
check(scheduled?.state === "queued" && (scheduled.detail || "").includes(startAt), `D is scheduled for ${startAt}`);

check((await call("DELETE", `/api/sessions/${a}`)).status === 200, "delete A to free a slot");
await waitFor(c, (s) => s?.phase === "Running", "C starts from the queue on its own", 120);
check((await session(d)).state === "queued", "D still waits for its time");

check((await call("POST", `/api/sessions/${d}/start`)).status === 200, "Start now on D");
await waitFor(d, (s) => s?.phase === "Running", "D runs when started by hand");

for (const name of [b, c, d].filter(Boolean)) await call("DELETE", `/api/sessions/${name}`);
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

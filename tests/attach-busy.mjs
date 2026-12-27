// A terminal's attach waits out an API server busy for a moment (multigr8-bb1):
// gr8s answers 503 while it checkpoints its store, and the pane got that error
// instead of its terminal. Past the patience, the refusal reaches the pane and the log.
//
//   node tests/attach-busy.mjs
import {startGuiOnFake} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1});
const pods = await (await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/pods`)).json();
const name = pods.items[0]?.metadata.name;

// What one attach says: its text frames, and whether binary (the terminal) came.
function attach() {
  return new Promise((resolve) => {
    const url = it.base.replace(/^http/, "ws") + `/ws/sessions/${encodeURIComponent(name)}/terminal`;
    const ws = new WebSocket(url, {headers: {Origin: it.base}});
    ws.binaryType = "arraybuffer";
    const said = [];
    let opened = false;
    ws.onopen = () => { opened = true; };
    ws.onmessage = (event) => { if (typeof event.data === "string") said.push(JSON.parse(event.data)); };
    ws.onclose = () => resolve({opened, said});
    ws.onerror = () => {};
    setTimeout(() => { ws.close(); }, 30000);
  });
}

check(!!name, `a session to attach to (${name})`);
it.fake.busyExecs(2);
const began = Date.now();
const waited = await attach();
check(!waited.said.some((m) => m.type === "error"), `two 503s are waited out (${JSON.stringify(waited.said)})`);
check(it.fake.stats().exec === 3, `and it tried three times (${it.fake.stats().exec})`);
check(Date.now() - began < 10000, `in a moment (${Date.now() - began} ms)`);

it.fake.busyExecs(1000);
const refused = await attach();
const error = refused.said.find((m) => m.type === "error");
check(/503.*store access/.test(error?.message || ""), `past its patience the pane is told why (${error?.message})`);
check(it.warnings.some((w) => w.includes(`terminal on ${name} refused`) && w.includes("503")),
      "and the log says so");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

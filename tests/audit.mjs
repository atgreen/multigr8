// The audit log (docs/prd.md, Phase 10): each action on a session is a Kubernetes
// Event on its claim, naming the action and who did it, a line on its timeline,
// and a line in its history; what was typed is not kept, only how much.
//
//   node tests/audit.mjs
//
// A GUI on the fake API.
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
const call = (method, p, body) => fetch(it.base + p, {method, headers: {Origin: it.base, "Content-Type": "application/json"},
                                                     body: body && JSON.stringify(body)});
const events = async () => (await (await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/events`)).json()).items;
const about = async (name) => (await events()).filter((e) => e.involvedObject.name === name);

await call("POST", "/api/sessions/s-load-0000/input", {text: "export TOKEN=hunter2", enter: true});
await call("PATCH", "/api/sessions/s-load-0000", {tags: ["flaky"]});
await call("POST", "/api/sessions/s-load-0000/stop");
check(await until(async () => (await about("s-load-0000")).length === 3, 5, 100), "three actions, three Events on the session's claim");
const list = await about("s-load-0000");
const stop = list.find((e) => e.reason === "Stop");
check(stop && stop.involvedObject.kind === "PersistentVolumeClaim" && stop.message.startsWith("operator@127.0.0.1: stopped"),
      `naming the action and who did it (${stop?.message})`);
const input = list.find((e) => e.reason === "Input");
check(input?.message.includes("typed 20 characters") && !JSON.stringify(list).includes("hunter2"),
      "what was typed is not kept, only how much");
check(list.some((e) => e.reason === "Tag" && e.message.includes("#flaky")), "a tag, with the tags");
check((await about("s-load-0001")).length === 0, "the other session has none");

const timeline = await (await call("GET", "/api/sessions/s-load-0000/timeline")).json();
check(JSON.stringify(timeline).includes("operator@127.0.0.1: stopped the session"), "the timeline shows it");
const history = await (await call("GET", "/api/sessions/s-load-0000/history")).json();
check(JSON.stringify(history).includes('"audit"') && JSON.stringify(history).includes("stopped the session"),
      "and the history keeps it");

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

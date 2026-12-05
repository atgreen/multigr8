// Hook events through the cluster's API (multigr8-ten): with no hook URL, the GUI
// follows each running session's event file with an exec of tail, and applies
// what it reads as the hook port would. A reconnection applies nothing twice, a
// bad line is dropped and counted, and no session is polled.
//
//   node tests/hook-events.mjs
//
// A GUI on the fake API, whose execs print the lines a session's file holds.
import {startGuiOnFake, sleep, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };
const line = (id, state, body = "") => `${id} ${state} ${Buffer.from(typeof body === "string" ? body : JSON.stringify(body)).toString("base64")}`;

const it = await startGuiOnFake({sessions: 3, running: 3, env: {MULTIGR8_HOOK_URL: "", MULTIGR8_HOOK_PORT: ""}});
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const name = (await sessions()).find((s) => s.agent === "claude").name;

// The fake ends every exec once it has printed: each stream reconnects, and is
// given the whole file again.
const file = [
  line("1764550000000000001", "working"),
  line("1764550000000000002", "doing", {tool_name: "Bash", tool_input: {command: "cargo test"}}),
  "not a hook line",
  line("1764550000000000003", "rm-rf"),
  line("1764550000000000004", "needs-input", {message: "Claude needs your permission to use WebFetch"}),
].join("\n") + "\n";
it.fake.onExec((e) => e.pod === name && e.command.join(" ").includes("tail") ? file : "");

const tails = () => it.fake.execs().filter((e) => e.pod === name && e.command.join(" ").includes("tail"));
check(await until(async () => (await sessions()).find((s) => s.name === name)?.state === "needs-you", 30),
      "the session needs you, from its file");
check(await until(async () => tails().length >= 3, 30), `its stream reconnected (${tails().length} execs)`);
check(tails()[0].command.includes("0") && tails()[1].command.includes("1000"),
      "the first starts at the end, a reconnection reads back");

const timeline = await (await fetch(`${it.base}/api/sessions/${name}/timeline`)).json();
const asked = timeline.filter((e) => e.text?.startsWith("needs-input: Claude needs your permission"));
check(asked.length === 1, `applied once across ${tails().length} connections (${asked.length})`);
check(timeline.some((e) => e.text?.includes("$ cargo test")), "with the tool call before it");

const annotations = it.fake.get("pods", name).metadata.annotations;
check(annotations["multigr8.gr8s.io/state"] === "needs-input", "the state is kept on the Pod, as from the port");

const health = await (await fetch(`${it.base}/api/health`)).json();
check(health.hookLinesDropped >= 2, `bad lines dropped and counted (${health.hookLinesDropped})`);
check(health.hookStreams === 3, `one stream for each running session (${health.hookStreams})`);

// Nothing else is asked of the sessions: no screen or tmux polling.
await sleep(1000);
const polls = it.fake.execs().filter((e) => !e.command.join(" ").includes("tail"));
check(polls.length === 0, `no session is polled (${polls.map((e) => e.command.join(" ")).join("; ")})`);
check(it.warnings.length === 0, `no warnings (${it.warnings.join(" | ")})`);

it.stop();
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

// Refused hosts explained in the terminal (docs/prd.md, Phase 7; multigr8-1uy.11):
// a connection held for approval, or refused, puts a line on the session's tmux
// status line saying which host and what to do, once, not once per retry.
//
//   node tests/refusals.mjs
//
// A GUI on the fake API, whose flow stream stands in for gr8s's.
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

// Flows are gr8s's, so the GUI follows them only with gr8s egress.
const it = await startGuiOnFake({sessions: 2, running: 2, env: {MULTIGR8_EGRESS: "gr8s"}});
check(await until(() => it.fake.flow({}) > 0, 15, 200), "the GUI follows the flow stream");
const told = (pod, text) => it.fake.execs().filter((e) => e.pod === pod && e.command.join(" ").includes("display-message")
                                                      && e.command.at(-1).includes(text));

for (let i = 0; i < 3; i++) it.fake.flow({pod: "s-load-0000", verdict: "PENDING", l7: {host: "PyPI.org"}});
check(await until(() => told("s-load-0000", "pypi.org").length > 0, 5, 100), "a held host is explained on the session's status line");
const line = told("s-load-0000", "pypi.org")[0].command.at(-1);
check(line.includes("approve it in multigr8"), `saying what to do (${line})`);
await sleep(1000);
check(told("s-load-0000", "pypi.org").length === 1, "once, though the agent tried three times");

it.fake.flow({pod: "s-load-0001", verdict: "DROPPED", l7: {host: "evil.example"}});
check(await until(() => told("s-load-0001", "evil.example was refused").length === 1, 5, 100), "a refused host, in its own words");
it.fake.flow({pod: "s-load-0001", verdict: "FORWARDED", l7: {host: "github.com"}});
await sleep(1000);
check(told("s-load-0001", "github.com").length === 0, "an allowed one says nothing");
check(!it.fake.execs().some((e) => e.pod === "s-load-0001" && e.command.join(" ").includes("pypi.org")),
      "and one session's refusals don't show in another");

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

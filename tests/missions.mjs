// Missions as the GUI sees them (docs/prd.md, Phase 2), against the fake API.
//
//   node tests/missions.mjs
//
// A Mission made in the cluster shows in /api/missions and on the event stream,
// with its project read from its repository, and its removal is announced.
import {sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 3});
const missionsUrl = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;

// The event stream, as a tab reads it.
const events = [];
const stream = await fetch(`${it.base}/api/events`);
(async () => {
  const reader = stream.body.getReader();
  let buffer = "";
  for (;;) {
    const {value, done} = await reader.read().catch(() => ({done: true}));
    if (done) return;
    buffer += new TextDecoder().decode(value);
    let end;
    while ((end = buffer.indexOf("\n\n")) >= 0) {
      const block = buffer.slice(0, end);
      buffer = buffer.slice(end + 2);
      const [head, data] = [block.split("\n")[0], block.split("\ndata: ")[1]];
      if (head.startsWith("event: ")) events.push({event: head.slice(7), data: JSON.parse(data)});
    }
  }
})();
check(await until(() => events.some((e) => e.event === "missions"), 10), "the event stream opens with the missions");

const created = await fetch(missionsUrl, {method: "POST", headers: {"Content-Type": "application/json"},
  body: JSON.stringify({apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission",
    metadata: {name: "flaky-tests"},
    spec: {brief: "Fix the flaky tests", strategy: "parallel", items: ["raft", "wal", "snapshot"],
           agent: "claude", repo: "https://github.com/atgreen/gr8s.git"}})});
check(created.status === 201, `the fake API takes a Mission (${created.status})`);

check(await until(async () => (await (await fetch(`${it.base}/api/missions`)).json()).length === 1, 10),
      "/api/missions lists it");
const [mission] = await (await fetch(`${it.base}/api/missions`)).json();
check(mission.name === "flaky-tests" && mission.strategy === "parallel" && mission.items === 3,
      `with its strategy and items (${JSON.stringify(mission)})`);
check(mission.project === "atgreen/gr8s", "and its project, from its repository");
check(events.some((e) => e.event === "mission" && e.data.name === "flaky-tests"), "a mission event announces it");

await fetch(`${missionsUrl}/flaky-tests`, {method: "DELETE"});
check(await until(() => events.some((e) => e.event === "mission-removed" && e.data.name === "flaky-tests"), 10),
      "its removal is announced");
check((await (await fetch(`${it.base}/api/missions`)).json()).length === 0, "and /api/missions forgets it");
await sleep(100);

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

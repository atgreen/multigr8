// Best of N (docs/prd.md, Phase 5): a best-of-3 mission's takes side by side, and
// keeping one stops the other two and marks them discarded.
//
//   node tests/compare.mjs
//
// A GUI on the fake API, whose exec stands in for git, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
it.fake.onExec(({pod, command}) => command.join(" ").includes("rev-list --count")
  ? `branch b\ncommits 1\nupstream none\nhead 1\nfile ${pod.endsWith("-2") ? 40 : 10}\t1\tsrc/onboarding.js\n` : "");
const missions = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;
await fetch(missions, {method: "POST", headers: {"Content-Type": "application/json"}, body: JSON.stringify({
  apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name: "onboarding"},
  spec: {brief: "Design the onboarding.", strategy: "bestOf", n: 3, agent: "claude"}})});

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate(`[...app.sessions.values()].filter((s) => s.mission === "onboarding").length`)) === 3, 20),
      "a best-of-3 mission makes its 3 takes");
await evaluate(`select({kind: "mission", key: "onboarding"}); true`);
await sleep(200);
// Compare waits for two or more marked results (multigr8-dmy.9): mark all three.
check(await evaluate(`document.querySelector("#compare").hidden`), "Compare waits for marked results");
await evaluate(`document.querySelector("#select-all").click(); true`);
await sleep(200);
check(await evaluate(`!document.querySelector("#compare").hidden && document.querySelector("#compare").textContent === "Compare 3 results"`),
      "with all three marked, it offers Compare 3 results");
await evaluate(`document.querySelector("#compare").click(); true`);
check(await until(async () => (await evaluate(`document.querySelectorAll("#drawer-body .compare tbody tr").length`)) === 3, 10),
      "Compare lists the 3 side by side");
check((await evaluate(`document.querySelector("#drawer-body .compare").textContent`)).includes("+40 −1"),
      "with what each changed");

const kept = await evaluate(`document.querySelector("#drawer-body [data-keep]").dataset.keep`);
const before = it.fake.stats()["delete pods"] || 0;
await evaluate(`window.confirm = () => true; document.querySelector("#drawer-body [data-keep]").click(); true`);
check(await until(() => (it.fake.stats()["delete pods"] || 0) - before === 2, 10, 100), "keeping one stops the other two");
check(await until(async () => (await evaluate(`[...app.sessions.values()].filter((s) => s.mission === "onboarding" && s.discarded).length`)) === 2, 10),
      "and marks them discarded, to be deleted later");
check(await evaluate(`!app.sessions.get(${JSON.stringify(kept)}).discarded`), "but not the one kept");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

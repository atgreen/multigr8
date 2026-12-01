// Templates (docs/prd.md, Phase 10): a mission, and a session, saved as templates
// from the palette, kept in the cluster, and made again from them in one step.
//
//   node tests/templates.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
const missions = `${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/missions`;
const spec = {brief: "Fix each flaky test.", strategy: "backlog", items: ["a", "b", "c"], parallel: 2,
              usageCeiling: 50, agent: "claude", repo: "https://github.com/example/repo-0"};
await fetch(missions, {method: "POST", headers: {"Content-Type": "application/json"},
  body: JSON.stringify({apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission", metadata: {name: "flakes-x1y2z"}, spec})});

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.missions.size")) === 1, 30);
const runPaletteItem = (label) => evaluate(`(async () => {
  openPalette();
  for (let i = 0; i < 40 && !palette.items.some((x) => x.label === ${JSON.stringify(label)}); i++) await new Promise((r) => setTimeout(r, 100));
  const i = palette.shown.findIndex((x) => x.label === ${JSON.stringify(label)});
  if (i < 0) { $("#palette").close(); return false; }
  runPalette(i);
  return true;
})()`);
const templates = async () => {
  const r = await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/configmaps/multigr8-templates`);
  return r.ok ? (await r.json()).data : {};
};

await evaluate(`select({kind: "mission", key: "flakes-x1y2z"}); window.prompt = () => "Nightly flakes"; true`);
check(await runPaletteItem("Save as template…"), "the palette offers Save as template for the selected mission");
check(await until(async () => "nightly-flakes" in await templates(), 5), "the template is kept in the cluster, in multigr8-templates");
const kept = JSON.parse((await templates())["nightly-flakes"]);
check(kept.kind === "mission" && kept.spec.parallel === 2 && kept.spec.usageCeiling === 50 && kept.spec.items.length === 3,
      "with the mission's strategy, items, parallel and usage ceiling");

check(await runPaletteItem("New from template: Nightly flakes"), "New from template is in the palette");
check(await until(async () => (await evaluate("app.missions.size")) === 2, 10), "and makes a mission in one step");
const made = (await (await fetch(missions)).json()).items.find((m) => m.metadata.name !== "flakes-x1y2z");
check(made.spec.strategy === "backlog" && made.spec.parallel === 2 && made.spec.usageCeiling === 50 &&
      JSON.stringify(made.spec.items) === JSON.stringify(spec.items) && made.spec.brief === spec.brief,
      `the same mission (${made.metadata.name})`);

// A session, from its pane.
await evaluate(`showView("panes"); openInPane("s-load-0000"); window.prompt = () => "Load template"; true`);
await sleep(500);
check(await runPaletteItem("Save as template…"), "the palette offers it for the focused session too");
check(await until(async () => "load-template" in await templates(), 5), "kept beside the first");
check(JSON.parse((await templates())["load-template"]).kind === "session", "as a session's");
const before = await evaluate("app.sessions.size");
check(await runPaletteItem("New from template: Load template"), "and New from template makes");
check(await until(async () => (await evaluate("app.sessions.size")) === before + 1, 10), "a session in one step");
const session = await evaluate(`[...app.sessions.values()].find((s) => s.name !== "s-load-0000" && !s.mission)`);
check(session?.agent === "claude" && session?.title === "Load 0", `like the first (${session?.name}, ${session?.title})`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

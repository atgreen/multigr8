// The boot log: a starting session's pane prints its steps as each begins, the one
// under way spinning and timed, a failure with why; it gives way to the terminal.
//
//   node tests/boot.mjs
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 1, 30);
const name = await evaluate("[...app.sessions.keys()][0]");
await evaluate(`showView("panes"); openInPane(${JSON.stringify(name)}); true`);
await until(async () => (await evaluate("app.panes.length")) === 1, 10);

// As the server sends it, mid-pull.
const ago = (s) => new Date(Date.now() - s * 1000).toISOString();
const steps = (pull, extra = []) => [
  {label: "scheduled on gvision", state: "done", since: ago(40), until: ago(39)},
  {label: "fencing the network (gr8s)", state: "done", since: ago(40), until: ago(38)},
  pull,
  {label: "cloning libffi/libffi", state: "todo"},
  {label: "starting claude", state: "todo"}, ...extra];
const starting = (boot) => evaluate(`(() => {
  const s = {...app.sessions.get(${JSON.stringify(name)}), state: "starting", phase: "Pending", boot: ${JSON.stringify(boot)}};
  app.sessions.set(s.name, s); renderPane(app.panes[0]); return true; })()`);
const lines = () => evaluate(`[...document.querySelectorAll(".boot-line")].map((l) => ({cls: l.className, text: l.querySelector(".boot-text").textContent,
  mark: l.querySelector(".boot-mark").textContent, time: l.querySelector(".boot-time").textContent,
  note: l.querySelector(".boot-note")?.textContent || ""}))`);

await starting(steps({label: "pulling multigr8-agent:a6a84da", state: "todo", since: ago(38)}));
let shown = await lines();
check(shown.length === 3, `what happened and the step under way, not what is to come (${shown.map((l) => l.text).join(" | ")})`);
check(shown[0].mark === "✓" && shown[0].time === "1s", `a done step is ticked and timed (${shown[0].mark} ${shown[0].time})`);
check(shown[2].cls.includes("now") && shown[2].cls.includes("typing"), "the step under way types itself in");
check(await evaluate(`!!document.querySelector(".boot-line.now .boot-cursor")`), "with a cursor after it");
const first = shown[2].mark;
await new Promise((r) => setTimeout(r, 1200));
shown = await lines();
check(shown[2].mark !== "✓" && /^\d+s$/.test(shown[2].time) && Number.parseInt(shown[2].time) >= 38,
      `it spins and counts (${first} → ${shown[2].mark}, ${shown[2].time})`);

// The pull finishes, the clone begins: one new line types in, the old ones don't again.
await starting(steps({label: "pulling multigr8-agent:a6a84da", state: "done", since: ago(38), until: ago(2)})
  .map((s) => s.label.startsWith("cloning") ? {...s, since: ago(2)} : s));
shown = await lines();
check(shown.length === 4 && shown[3].text === "cloning libffi/libffi" && shown[3].cls.includes("typing"),
      "the next step prints as it begins");
check(!shown[2].cls.includes("typing") && shown[2].time === "36s", `and the pull stays, timed (${shown[2].time})`);

// A failure says why.
await starting(steps({label: "pulling multigr8-agent:a6a84da", state: "failed", since: ago(38),
                      note: "ImagePullBackOff: Back-off pulling image"}));
shown = await lines();
check(shown[2].mark === "✗" && shown[2].note.includes("ImagePullBackOff"), "a failed step is crossed, with why");
check(shown.length === 3 && !shown.some((l) => l.cls.includes("now")), "and nothing is under way after it");

// Running: the log gives way to the terminal.
await evaluate(`(() => { const s = {...app.sessions.get(${JSON.stringify(name)}), state: "working", phase: "Running", boot: null};
  app.sessions.set(s.name, s); renderPane(app.panes[0]); return true; })()`);
check(await evaluate(`$(".pane-message").classList.contains("leaving")`), "running, the log scrolls away");
check(await until(async () => await evaluate(`$(".pane-message").hidden && !$(".terminal-host").hidden`), 5), "and the terminal takes its place");

// Reduced motion: the same steps, still.
await cdp("Emulation.setEmulatedMedia", {features: [{name: "prefers-reduced-motion", value: "reduce"}]});
await starting(steps({label: "pulling multigr8-agent:a6a84da", state: "todo", since: ago(5)}));
shown = await lines();
check(shown[2].mark === "▸" && !shown.some((l) => l.cls.includes("typing")), "with reduced motion, no spinner and no typing");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

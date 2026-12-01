// The command palette (docs/prd.md, Phase 4): Ctrl+K, a few letters, Enter.
//
//   node tests/palette.mjs
//
// A GUI on the fake API with 200 sessions in 3 missions, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 200, running: 50, missions: 3});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 200, 30), "the page knows the 200 sessions");

const press = async (key, modifiers = 0) => {
  const code = key.length === 1 ? `Key${key.toUpperCase()}` : key;
  const vk = {Enter: 13, ArrowDown: 40, ArrowUp: 38, Escape: 27}[key] || key.toUpperCase().charCodeAt(0);
  await cdp("Input.dispatchKeyEvent", {type: "keyDown", key, code, windowsVirtualKeyCode: vk, modifiers,
                                       text: key === "Enter" ? "\r" : undefined});
  await cdp("Input.dispatchKeyEvent", {type: "keyUp", key, code, windowsVirtualKeyCode: vk, modifiers});
};
const type = (text) => cdp("Input.insertText", {text});

await press("k", 2);   // Ctrl+K
check(await until(async () => evaluate(`document.querySelector("#palette").open`), 3, 50), "Ctrl+K opens the palette");
await type("load 173");
await sleep(150);
check((await evaluate(`document.querySelector("#palette-list .chosen .palette-label")?.textContent`)) === "Load 173",
      "a few letters choose the session they name");
await press("Enter");
check(await until(async () => (await evaluate(`app.panes[0]?.name`)) === "s-load-0173", 5),
      "and Enter opens it");

await press("k", 2);
await type("mis 2");
await sleep(150);
check((await evaluate(`document.querySelector("#palette-list .chosen .palette-label")?.textContent`)) === "mission-2",
      "a mission is found as easily");
await press("Enter");
check(await until(async () => (await evaluate(`app.selection.kind === "mission" && app.selection.key === "mission-2" && app.view === "wall"`)), 3),
      "and Enter shows it on the wall");

await press("k", 2);
await type("new mis");
await sleep(150);
await press("Enter");
check(await until(async () => evaluate(`document.querySelector("#mission-dialog").open`), 3, 50), "an action runs: New mission opens its dialog");
await evaluate(`document.querySelector("#mission-dialog").close(); true`);

await press("k", 2);
await type("zzzzqqq");
await sleep(150);
check((await evaluate(`document.querySelectorAll("#palette-list li").length`)) === 0, "nothing matching shows nothing");
await press("Escape");
check(await until(async () => !(await evaluate(`document.querySelector("#palette").open`)), 3, 50), "Escape closes it");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

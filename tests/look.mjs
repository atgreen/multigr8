// The look (multigr8-dmy.11): Inter and IBM Plex Mono served from the GUI itself, the
// palette's cobalt accent on the primary action, a visible keyboard focus, and each
// state badge with a mark beside its word.
//
//   node tests/look.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 5, running: 5});
for (const f of ["inter-latin-400-normal", "inter-latin-600-normal", "ibm-plex-mono-latin-400-normal", "ibm-plex-mono-latin-600-normal"]) {
  const r = await fetch(`${it.base}/static/${f}.woff2`);
  check(r.ok && r.headers.get("content-type") === "font/woff2" && (await r.arrayBuffer()).byteLength > 10000, `${f} is served as font/woff2`);
}
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setEmulatedMedia", {features: [{name: "prefers-color-scheme", value: "light"}]});
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
await sleep(500);
check(await evaluate(`document.fonts.check('14px "Inter"') && document.fonts.check('13px "IBM Plex Mono"')`), "both fonts load");
check((await evaluate(`getComputedStyle(document.body).fontFamily`)).startsWith('"Inter"') || (await evaluate(`getComputedStyle(document.body).fontFamily`)).startsWith("Inter"),
      `the interface is in Inter (${await evaluate(`getComputedStyle(document.body).fontFamily`)})`);
check(await evaluate(`getComputedStyle($("#new-session")).backgroundColor`) === "rgb(36, 83, 212)", "the primary action is cobalt");
check(await evaluate(`getComputedStyle(document.body).backgroundColor`) === "rgb(246, 244, 239)", "on warm off-white");
// A visible focus.
await evaluate(`$("#palette-button").focus({focusVisible: true}); true`);
await cdp("Input.dispatchKeyEvent", {type: "keyDown", key: "Tab", code: "Tab", windowsVirtualKeyCode: 9});
await cdp("Input.dispatchKeyEvent", {type: "keyUp", key: "Tab", code: "Tab", windowsVirtualKeyCode: 9});
await sleep(100);
check(await evaluate(`(() => { const s = getComputedStyle(document.activeElement); return s.outlineStyle === "solid" && parseFloat(s.outlineWidth) >= 2; })()`),
      `keyboard focus is outlined (${await evaluate(`document.activeElement?.id`)})`);
// A state is a word and a mark.
const mark = await evaluate(`(() => { const b = stateBadge({name: "x", state: "working", workspaceState: "online", agentState: "working"});
  document.body.append(b); const m = getComputedStyle(b, "::before").content; b.remove(); return m; })()`);
check(mark === '"●"', `a badge has its mark (${mark})`);
// The terminal font.
await evaluate(`openInPane(railOrder()[0])`);
check(await until(async () => (await evaluate(`app.panes[0]?.term?.options.fontFamily || ""`)).startsWith("'IBM Plex Mono'"), 10), "terminals are in IBM Plex Mono");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

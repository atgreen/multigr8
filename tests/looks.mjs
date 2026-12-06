// The Acme look (multigr8-vqn): chosen in Settings or the palette, kept by the
// browser across reloads, applied before the page paints, and the terminals' too.
//
//   node tests/looks.mjs [DIR]
//
// A GUI on the fake API, in headless Chrome. With DIR, screenshots of each look go there.
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };
const shots = process.argv[2];

const it = await startGuiOnFake({sessions: 12, running: 9});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setDeviceMetricsOverride", {width: 1400, height: 860, deviceScaleFactor: 1, mobile: false});
const loaded = async () => until(async () => (await evaluate("typeof app === 'object' && app.sessions.size")) === 12, 30);
const shoot = async (name) => {
  if (!shots) return;
  await sleep(400);
  const {data} = (await cdp("Page.captureScreenshot", {format: "png"})).result;
  fs.writeFileSync(path.join(shots, `${name}.png`), Buffer.from(data, "base64"));
};
const look = () => evaluate("document.documentElement.dataset.look || 'quiet'");
const css = (selector, property) => evaluate(`getComputedStyle(document.querySelector(${JSON.stringify(selector)})).${property}`);

await cdp("Page.navigate", {url: it.base + "/"});
check(await loaded(), "the page is up");
check(await look() === "quiet", "it starts in the Quiet look");
await shoot("quiet-overview");

// Settings offers both; Acme turns the page yellow and cyan.
await evaluate("showSettings()");
check(await until(async () => (await evaluate(`!!document.querySelector('#drawer-body button[data-look="acme"]')`)), 5),
      "Settings offers the looks");
await evaluate(`document.querySelector('#drawer-body button[data-look="acme"]').click()`);
check(await look() === "acme", "choosing Acme sets it");
check(await evaluate(`document.querySelector('#drawer-body button[data-look="acme"]').getAttribute("aria-pressed")`) === "true",
      "and Settings shows it chosen");
await shoot("acme-settings");
await evaluate(`document.querySelector("#drawer").close()`);
check(await css(".wall", "backgroundColor") === "rgb(255, 255, 234)", "the overview is Acme's yellow");
check(await css(".bar", "backgroundColor") === "rgb(234, 255, 255)", "the header is a cyan tag");
check(await css("body", "backgroundColor") === "rgb(136, 136, 204)", "on rio's periwinkle");
check(await css("button", "borderTopLeftRadius") === "0px", "with square corners");
check(/Lucida Console|DejaVu Sans Mono/.test(await css("body", "fontFamily")), "in one monospace face");
await shoot("acme-overview");

// A session's pane: its terminal takes the look, and back.
const name = await evaluate("[...app.sessions.values()].find((s) => s.workspaceState === 'online')?.name");
await evaluate(`openInPane(${JSON.stringify(name)})`);
check(await until(async () => (await evaluate("!!app.panes[0]?.term")), 10), "a pane opens with its terminal");
check(await evaluate("app.panes[0].term.options.theme.background") === "#ffffea", "its terminal is yellow");
check(await evaluate("app.panes[0].term.options.minimumContrastRatio") === 4.5, "and raises faint colours on it");
await shoot("acme-pane");

// Kept across a reload, and set before app.js runs.
await cdp("Page.reload", {});
check(await loaded(), "the page reloads");
check(await look() === "acme", "the look is kept");
check(await evaluate(`document.querySelector('script[src="/static/look.js"]')?.compareDocumentPosition(document.querySelector('script[src="/static/app.js"]')) & Node.DOCUMENT_POSITION_FOLLOWING`) > 0,
      "set by look.js, ahead of app.js");

if (shots) {
  await cdp("Emulation.setDeviceMetricsOverride", {width: 390, height: 800, deviceScaleFactor: 2, mobile: true});
  await shoot("acme-phone");
  await cdp("Emulation.setDeviceMetricsOverride", {width: 1400, height: 860, deviceScaleFactor: 1, mobile: false});
}

// The palette switches back.
const labels = await evaluate("JSON.stringify(paletteItems().map((i) => i.label))");
check(labels.includes("Look: Quiet") && !labels.includes("Look: Acme"), "the palette offers the other look");
await evaluate(`paletteItems().find((i) => i.label === "Look: Quiet").run()`);
check(await look() === "quiet", "and switches back to Quiet");
check(await css(".bar", "backgroundColor") !== "rgb(234, 255, 255)", "the header leaves Acme's cyan");
await cdp("Page.reload", {});
check(await loaded() && await look() === "quiet", "Quiet is kept too");

it.stop();
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

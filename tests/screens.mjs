// Screens pushed from the Pod (docs/prd.md, Phase 3): the GUI keeps the latest,
// serves it, shows its last line on the tile of an agent without tool hooks, and
// shows the screen when you rest on a tile.
//
//   node tests/screens.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 20, running: 20});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const screen = (name, text) => fetch(`${it.hooks}/hook/${name}?state=screen`, {method: "POST", body: text,
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const all = await (await fetch(`${it.base}/api/sessions`)).json();
const bash = all.find((s) => s.agent === "bash").name;

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 20, 30), "the page knows the sessions");

const t0 = Date.now();
check((await screen(bash, "$ cargo build\n   Compiling multigr8 v0.1.0\n   Compiling serde v1.0\n\n")).status === 204, "a screen is taken");
const served = await (await fetch(`${it.base}/api/sessions/${bash}/screen`)).json();
check(served.text.includes("Compiling serde") && served.time, "and served back, with when");
check(await until(async () => (await evaluate(`document.querySelector('li[data-name="${bash}"] .session-note.doing')?.textContent`))
                               === "Compiling serde v1.0", 3, 50),
      `its last line is the tile's live line (${Date.now() - t0} ms)`);

// Resting on the tile shows the screen.
const box = JSON.parse(await evaluate(`JSON.stringify(document.querySelector('li[data-name="${bash}"]').getBoundingClientRect())`));
await cdp("Input.dispatchMouseEvent", {type: "mouseMoved", x: box.left + 40, y: box.top + 40});
check(await until(async () => (await evaluate(`!document.querySelector("#peek").hidden`)), 3, 50), "resting on a tile shows its screen");
check((await evaluate(`document.querySelector("#peek pre").textContent`)).includes("Compiling multigr8"), "with what was on it");
await cdp("Input.dispatchMouseEvent", {type: "mouseMoved", x: 5, y: 5});
await sleep(300);
check(await evaluate(`document.querySelector("#peek").hidden`), "and moving away hides it");

// However much is posted, the GUI keeps a screenful.
await screen(bash, Array.from({length: 1000}, (_, i) => `line ${i} ${"x".repeat(500)}`).join("\n"));
const capped = (await (await fetch(`${it.base}/api/sessions/${bash}/screen`)).json()).text;
check(capped.split("\n").length <= 60 && capped.length < 60 * 241, `a huge screen is capped (${capped.length} chars kept)`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

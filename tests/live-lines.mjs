// Live lines (docs/prd.md, Phase 3): each session's tool calls become one line on
// its tile, within 2 s, for 100 sessions at once.
//
//   node tests/live-lines.mjs
//
// A GUI on the fake API with 100 running sessions, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const doing = (name, event) => fetch(`${it.hooks}/hook/${name}?state=doing`, {method: "POST",
  body: JSON.stringify(event),
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`,
            "Content-Type": "application/json"}});

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 100, 30), "the page knows the 100 sessions");

const names = (await sessions()).map((s) => s.name);
const t0 = Date.now();
await Promise.all(names.map((name, i) => doing(name, {tool_name: "Bash", tool_input: {command: `make test-${i}`}})));
const want = new Map(names.map((name, i) => [name, `$ make test-${i}`]));
check(await until(async () => (await sessions()).every((s) => s.doing === want.get(s.name)), 5, 100),
      `every session's line is in the API (${Date.now() - t0} ms)`);
const shown = await until(async () => {
  const tiles = await evaluate(`[...document.querySelectorAll("#session-list li")].map((li) =>
    [li.dataset.name, li.querySelector(".session-note.doing")?.textContent || ""])`);
  return tiles.length > 0 && tiles.every(([name, line]) => line === want.get(name));
}, 5, 100);
check(shown && Date.now() - t0 < 2000, `every tile in view shows its line (${Date.now() - t0} ms; target under 2000)`);

// A second line within the second still arrives, held back for at most a second.
await doing(names[0], {tool_name: "Edit", tool_input: {file_path: "/home/agent/work/src/app.js"}});
await doing(names[0], {tool_name: "Read", tool_input: {file_path: "/home/agent/work/README.md"}});
check(await until(async () => (await evaluate(`app.sessions.get("${names[0]}").doing`)) === "reading README.md", 3, 100),
      "the latest of two lines in one second reaches the page");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// Stuck detection (docs/prd.md, Phase 3): a working session that stops moving shows
// as stuck, in the Inbox and the Stuck view, within seconds of the threshold, and
// leaves it at its next change.
//
//   node tests/stuck.mjs
//
// A GUI on the fake API with a 5 s threshold, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 10, running: 10, env: {MULTIGR8_STUCK_SECONDS: "5"}});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hook = (name, state, body = "") => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST", body,
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const name = (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.agent === "claude").name;
const state = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.name === name).state;

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 10, 30), "the page is up");

await hook(name, "working");
await hook(name, "screen", "running the suite...");
check(await state() === "working", "a session that just moved is working");
const t0 = Date.now();
check(await until(async () => (await evaluate(`app.sessions.get("${name}").state`)) === "stuck", 15, 200),
      `quiet past the threshold, it turns stuck on the page (${((Date.now() - t0) / 1000).toFixed(1)} s; threshold 5 s)`);
const count = (key) => key === "inbox:" ? evaluate(`Number($("#main-inbox-count").textContent || 0)`)
  : key.startsWith("view:") ? evaluate(`(renderFilterBar(), Number(document.querySelector('#filter-bar [data-filter="${key.slice(5)}"] .filter-count')?.textContent))`)
  : evaluate(`Number(document.querySelector('#navigator [data-nav="${key}"] .nav-count')?.textContent)`);
check(await count("view:stuck") === 1, "the Stuck view counts it");
check(await count("inbox:") >= 1, "and so does the Inbox");
check((await evaluate(`document.querySelector('li[data-name="${name}"] .badge')?.textContent`)) === "Blocked", "its tile says its agent is Blocked");

await hook(name, "screen", "running the suite... 40 passed");
check(await until(async () => (await evaluate(`app.sessions.get("${name}").state`)) === "working", 5, 100),
      "its next change makes it working again");

// The same two screens over and over is stuck however recent.
for (let i = 0; i < 4; i++) { await hook(name, "screen", "retrying..."); await hook(name, "screen", "error: timeout"); }
check(await until(async () => (await state()) === "stuck", 5, 100), "a screen looping between two is stuck");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

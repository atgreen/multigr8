// The phone layout (docs/prd.md, Phase 4): at 390 x 844 the page opens on the Inbox,
// cards fit the width, the wall is one tap away, and the navigator is behind ☰.
//
//   node tests/phone.mjs
//
// A GUI on the fake API, in headless Chrome as a phone.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 20, running: 20, missions: 2});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const names = (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.agent === "claude").map((s) => s.name);
for (const name of names.slice(0, 3)) {
  await fetch(`${it.hooks}/hook/${name}?state=needs-input`, {method: "POST", body: JSON.stringify({message: "May I push?"}),
    headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
}

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setDeviceMetricsOverride", {width: 390, height: 844, deviceScaleFactor: 2, mobile: true});
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 20, 30), "the page is up");
await sleep(400);

check(await evaluate(`app.selection.kind === "inbox"`), "a phone opens on the Inbox");
check(await evaluate(`document.querySelectorAll("#inbox .card").length`) === 3, "with its three cards");
check(await evaluate(`[...document.querySelectorAll("#inbox .card")].every((c) => c.getBoundingClientRect().right <= 390)`),
      "each card fits the width");
check(await evaluate(`document.documentElement.scrollWidth <= 390`), "and nothing scrolls sideways");
// The main navigation, on its own row (multigr8-dmy.4).
check(await evaluate(`[...document.querySelectorAll("[data-main]")].every((b) => b.getBoundingClientRect().width > 0 && b.getBoundingClientRect().right <= 390)`),
      "the main navigation shows, on screen");
check((await evaluate(`$("#main-inbox-count").textContent`)) === "3", "Inbox says how many need you");

await evaluate(`document.querySelector('[data-main="sessions"]').click(); true`);
await sleep(300);
check(await evaluate(`app.selection.kind === "view" && document.querySelectorAll("#session-list li").length > 0`),
      "one tap on Sessions shows the wall");
check(await evaluate(`new Set([...document.querySelectorAll("#session-list li")].map((li) => li.style.left)).size === 1`),
      "in one column");

await evaluate(`document.querySelector("#rail-toggle").click(); true`);
check(await evaluate(`getComputedStyle(document.querySelector("#rail")).display !== "none"`), "☰ shows the navigator");
await evaluate(`document.querySelector('#navigator [data-nav="mission:mission-1"]').click(); true`);
await sleep(200);
check(await evaluate(`getComputedStyle(document.querySelector("#rail")).display === "none" && app.selection.key === "mission-1"`),
      "choosing a mission hides it again and shows the mission");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

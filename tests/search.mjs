// Search everywhere (docs/prd.md, Phase 10): among 100 sessions, a word in one
// session's timeline and another in a second session's screen are each found, in
// under 200 ms, and the palette lists the match and opens it.
//
//   node tests/search.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
// A timeline entry: tagging is audited onto it.
await fetch(`${it.base}/api/sessions/s-load-0042`, {method: "PATCH", headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({tags: ["zebracorn"]})});
// A screen, as a session pushes it.
await fetch(`${it.hooks}/hook/s-load-0077?state=screen`, {method: "POST",
  body: "$ make test\nFAIL TestQuokkaElection (3.2s)\n",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update("hook:s-load-0077").digest("base64url")}`}});

const search = async (q) => {
  const start = performance.now();
  const matches = await (await fetch(`${it.base}/api/search?q=${encodeURIComponent(q)}`)).json();
  return {matches, ms: performance.now() - start};
};
let worst = 0;
for (let i = 0; i < 10; i++) worst = Math.max(worst, (await search("zebracorn")).ms);
const timeline = (await search("zebracorn")).matches;
check(timeline.length === 1 && timeline[0].session === "s-load-0042" && timeline[0].where === "timeline",
      "a word in one session's timeline finds that session");
check(worst < 200, `in under 200 ms among 100 sessions (worst of 10: ${worst.toFixed(1)} ms)`);
const screen = (await search("quokkaelection")).matches;
check(screen.length === 1 && screen[0].session === "s-load-0077" && screen[0].where === "screen" && screen[0].snippet.includes("FAIL TestQuokkaElection"),
      "a word on another's screen finds it, with the line around it");
check((await search("nothing-says-this")).matches.length === 0, "a word nobody said finds nothing");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 100, 30);
await evaluate(`openPalette(); const i = document.querySelector("#palette-input"); i.value = "zebracorn";
  i.dispatchEvent(new Event("input")); true`);
check(await until(async () => await evaluate(`palette.shown.some((x) => x.kind === "found" && x.session === "s-load-0042")`), 5),
      "the palette lists the match as you type");
await evaluate(`runPalette(palette.shown.findIndex((x) => x.kind === "found")); true`);
check(await until(async () => (await evaluate(`document.querySelector("#drawer").open && document.querySelector("#drawer-body").textContent.includes("zebracorn")`)), 5),
      "and choosing it opens the session's timeline at it");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

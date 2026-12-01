// Review at scale (docs/prd.md, Scale targets; multigr8-oxs): 100 sessions in one
// project, 30 of them finished. Opening Review shows 30 cards, each with its
// overlaps, without asking each session's git more than about once: summaries are
// shared between the cards that need them, and a recent one is reused.
//
//   node tests/scale-review.mjs
//
// A GUI on the fake API, whose exec stands in for git, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100, repos: 1});
it.fake.onExec(({pod, command}) => command.join(" ").includes("rev-list --count")
  ? `branch b-${pod}\ncommits 1\nupstream none\nhead 1\nfile 5\t1\tsrc/${Number(pod.slice(-4)) % 7}.lisp\n` : "");
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
for (let i = 0; i < 30; i++) {
  const name = `s-load-${String(i).padStart(4, "0")}`;
  await fetch(`${it.hooks}/hook/${name}?state=finished`, {method: "POST", body: "",
    headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
}
const summaries = () => it.fake.execs().filter((e) => e.command.join(" ").includes("rev-list --count")).length;

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 100, 30);
const before = summaries();
await evaluate(`select({kind: "review"}); true`);
check(await until(async () => (await evaluate(`document.querySelectorAll("#review .card").length`)) === 30, 10), "Review shows the 30 finished");
check(await until(async () => (await evaluate(`[...document.querySelectorAll("#review .card-overlaps")].filter((e) => e.textContent.includes("also changed")).length`)) === 30, 60),
      "each with its overlaps");
await sleep(2000);
const first = summaries() - before;
check(first <= 110, `asking git about each of the 100 sessions about once (${first} summaries)`);

await cdp("Page.reload", {});
await until(async () => (await evaluate("app.sessions?.size")) === 100, 30);
await evaluate(`select({kind: "review"}); true`);
await until(async () => (await evaluate(`[...document.querySelectorAll("#review .card-overlaps")].filter((e) => e.textContent.includes("also changed")).length`)) === 30, 60);
await sleep(2000);
const again = summaries() - before - first;
check(again <= 5, `opening it again soon after asks git almost nothing (${again})`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

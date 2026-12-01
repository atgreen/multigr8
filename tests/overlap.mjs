// The overlap radar (docs/prd.md, Phase 5): two sessions in one project that changed
// the same file are flagged on each other's review cards, a third that didn't is
// not, Tell reaches the other one, and Push asks first.
//
//   node tests/overlap.mjs
//
// A GUI on the fake API, whose exec stands in for git, in headless Chrome. The fake's
// sessions 0, 17 and 34 share a repository.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 40, running: 40});
const edits = {"s-load-0000": "src/raft.lisp", "s-load-0017": "src/raft.lisp", "s-load-0034": "src/wal.lisp"};
it.fake.onExec(({pod, command}) => command.join(" ").includes("rev-list --count")
  ? `branch b-${pod}\ncommits 1\nupstream none\nhead 1\n${edits[pod] ? `file 5\t1\t${edits[pod]}\n` : ""}` : "");
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
for (const name of Object.keys(edits)) {
  await fetch(`${it.hooks}/hook/${name}?state=finished`, {method: "POST", body: "",
    headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
}

const overlaps = await (await fetch(`${it.base}/api/sessions/s-load-0000/overlaps`)).json();
check(overlaps.length === 1 && overlaps[0].session === "s-load-0017" && overlaps[0].files[0] === "src/raft.lisp",
      "the API finds the session that changed the same file");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 40, 30);
await evaluate(`select({kind: "review"}); true`);
const cardText = (name) => evaluate(`document.querySelector('#review .card[data-name="${name}"] .card-overlaps')?.textContent || ""`);
check(await until(async () => (await cardText("s-load-0000")).includes("Load 17 also changed src/raft.lisp"), 10),
      "a card warns of the other session and the file");
check(await until(async () => (await cardText("s-load-0017")).includes("Load 0 also changed src/raft.lisp"), 10),
      "and the other's card warns back");
await sleep(500);
check((await cardText("s-load-0034")) === "", "a session that changed another file is not flagged");

await evaluate(`document.querySelector('#review .card[data-name="s-load-0000"] [data-tell]').click(); true`);
check(await until(() => it.fake.execs().some((e) => e.pod === "s-load-0017" && e.command.join(" ").includes("also changed src/raft.lisp")), 5, 100),
      "Tell types a note into the other session");

await evaluate(`window.__asked = []; window.confirm = (m) => { __asked.push(m); return false; };
  document.querySelector('#review .card[data-name="s-load-0000"] [data-act="push"]').click(); true`);
await sleep(500);
check((await evaluate(`__asked[0] || ""`)).includes("also changed src/raft.lisp"), "Push asks first, naming the overlap");
check(!it.fake.execs().some((e) => e.pod === "s-load-0000" && e.command.join(" ").includes("git push")), "and pushes nothing when told no");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

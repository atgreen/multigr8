// The review queue (docs/prd.md, Phase 5): a card per finished session with what it
// changed, and Push and Send back reaching it.
//
//   node tests/review.mjs
//
// A GUI on the fake API, whose exec stands in for git, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 6, running: 6});
let ahead = 2;
it.fake.onExec(({command}) => {
  const script = command.join(" ");
  if (script.includes("@@ahead")) return `@@branch main\n@@base origin/main abc123\n@@ahead ${ahead}\n@@remote https://github.com/a/b.git\n@@status\n## main...origin/main\n@@patch\n`;
  return script.includes("rev-list --count")
    ? "branch multigr8/fix-raft\ncommits 2\nupstream none\nremote https://github.com/a/b.git\nfile 10\t2\tsrc/raft.lisp\nfile 3\t0\ttests/raft-test.lisp\nnew NOTES.md\n"
    : "";
});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const names = (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.agent === "claude").map((s) => s.name);
const finished = names.slice(0, 2);
for (const name of finished) {
  await fetch(`${it.hooks}/hook/${name}?state=finished`, {method: "POST", body: "",
    headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
}

const summary = await (await fetch(`${it.base}/api/sessions/${finished[0]}/summary`)).json();
check(summary.files.length === 3 && summary.insertions === 13 && summary.pushed === false, "the summary reads git's answer");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 6, 30);
await evaluate(`select({kind: "review"}); true`);
check(await until(async () => (await evaluate(`document.querySelectorAll("#review .card").length`)) === 2, 5),
      "Review shows a card for each finished session");
check(await until(async () => (await evaluate(`document.querySelector("#review .card .summary").textContent`))
                                === "3 files · +13 −2 · 2 commits · not pushed", 5),
      "each says what it changed");
check((await evaluate(`document.querySelector("#review .card .card-files").textContent`)).includes("src/raft.lisp"),
      "and which files");

check(await until(async () => (await evaluate(`document.querySelector('#review .card [data-act="push"]').textContent`))
                                === "Push 2 commits to origin/multigr8/fix-raft", 5),
      "Push says what it sends and where");

// The diff's Push: only with something to push (multigr8-tpo).
await evaluate(`showReview(${JSON.stringify(finished[0])}); true`);
check(await until(async () => (await evaluate(`document.querySelector("#drawer-actions button")?.textContent`)) === "Push 2 commits to origin/main", 5),
      "the diff offers Push with the count and destination");
check((await evaluate(`document.querySelector("#drawer-body .push-note").textContent`)).includes("github.com/a/b"), "and names the remote");
ahead = 0;
await evaluate(`showReview(${JSON.stringify(finished[0])}); true`);
check(await until(async () => (await evaluate(`document.querySelector("#drawer-body .push-note")?.textContent`)) === "Nothing to push: origin/main has every commit.", 5),
      "a clean review says there is nothing to push");
check(await evaluate(`!document.querySelector("#drawer-actions button")`), "and offers no Push");
await evaluate(`document.querySelector("#drawer").close(); true`);

await evaluate(`window.prompt = () => "Also cover the leader change."; document.querySelector('#review .card [data-act="send back"]').click(); true`);
check(await until(() => it.fake.execs().some((e) => e.command.includes("Also cover the leader change.")), 5, 100),
      "Send back types the notes into the agent");
await evaluate(`document.querySelector('#review .card [data-act="push"]').click(); true`);
check(await until(() => it.fake.execs().some((e) => e.command.join(" ").includes("git push")), 5, 100), "Push runs git push in the session");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

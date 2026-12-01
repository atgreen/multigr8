// Shared lessons (docs/prd.md, Phase 10): notes a session was sent back with, kept
// as a lesson for its project, reach the next session made in that project, and
// not one in another.
//
//   node tests/lessons.mjs
//
// A GUI on the fake API, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const name = "s-load-0000";   // in example/repo-0
await fetch(`${it.hooks}/hook/${name}?state=finished`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 2, 30);
await evaluate(`select({kind: "review"}); true`);
await until(async () => (await evaluate(`document.querySelectorAll("#review .card").length`)) === 1, 10);
await evaluate(`window.prompt = () => "Run make test-fast; make test takes an hour.";
  document.querySelector('#review [data-act="send back"]').click(); true`);
check(await until(async () => await evaluate(`!!document.querySelector('#toasts [data-toast-action="Keep as lesson"]')`), 5),
      "Send back offers to keep the notes as a lesson, without asking");
await evaluate(`document.querySelector('#toasts [data-toast-action="Keep as lesson"]').click(); true`);
check(await until(() => it.fake.execs().some((e) => e.pod === name && e.command.join(" ").includes("make test-fast")), 5, 100),
      "Send back sends the notes to the session");
const configMap = `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/configmaps/multigr8-lessons`;
check(await until(async () => {
  const r = await fetch(configMap);
  return r.ok && JSON.stringify((await r.json()).data).includes("Run make test-fast");
}, 5), "and keeps them as a lesson for example/repo-0, in the cluster");

const make = async (repo) => (await (await fetch(`${it.base}/api/sessions`, {method: "POST",
  headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({agent: "claude", title: "next", prompt: "Fix the build.", repo})})).json()).name;
const promptOf = async (session) => {
  const pod = await (await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/pods/${session}`)).json();
  return pod.spec.containers[0].env.find((e) => e.name === "MULTIGR8_PROMPT")?.value || "";
};
const same = await make("https://github.com/example/repo-0");
const sameRepo = await promptOf(same);
check(sameRepo.startsWith("Fix the build.") && sameRepo.includes("Run make test-fast"), "the next session in the project is told the lesson");
const other = await promptOf(await make("https://github.com/example/repo-5"));
check(other.startsWith("Fix the build.") && !other.includes("make test-fast"), "one in another project is not");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

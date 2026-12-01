// Pull requests (docs/prd.md, Phase 5): Open PR asks GitHub for one with the session's
// branch, title and changes; Merge waits for checks that passed, then squashes.
//
//   node tests/pull-requests.mjs
//
// A GUI on the fake API, with a stand-in for GitHub, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import {freePort, openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

// GitHub, as far as this needs it.
const requests = [];
let ci = "failure";
const githubPort = await freePort();
http.createServer((request, response) => {
  let body = "";
  request.on("data", (c) => { body += c; });
  request.on("end", () => {
    requests.push({method: request.method, url: request.url, auth: request.headers.authorization, body: body && JSON.parse(body)});
    const send = (status, json) => { response.writeHead(status, {"Content-Type": "application/json"}); response.end(JSON.stringify(json)); };
    if (request.url === "/repos/example/repo-0") return send(200, {default_branch: "main"});
    if (request.method === "POST" && request.url === "/repos/example/repo-0/pulls") return send(201, {number: 7, html_url: "https://github.com/example/repo-0/pull/7"});
    if (request.url.endsWith("/status")) return send(200, {state: ci === "success" ? "success" : "failure", total_count: 1});
    if (request.url.endsWith("/check-runs")) return send(200, {check_runs: []});
    if (request.method === "PUT" && request.url === "/repos/example/repo-0/pulls/7/merge") return send(200, {merged: true, sha: "abc123"});
    send(404, {message: "Not Found"});
  });
}).listen(githubPort, "127.0.0.1");

const it = await startGuiOnFake({sessions: 2, running: 2,
  env: {MULTIGR8_GITHUB_API: `http://127.0.0.1:${githubPort}`, MULTIGR8_GITHUB_TOKEN: "ghp_operator"}});
it.fake.onExec(({command}) => command.join(" ").includes("rev-list --count")
  ? "branch multigr8/fix-raft\ncommits 2\nupstream 0\nhead 0123abcd\nfile 10\t2\tsrc/raft.lisp\n" : "");
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const name = "s-load-0000";
await fetch(`${it.hooks}/hook/${name}?state=finished`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 2, 30);
await evaluate(`window.confirm = () => true; select({kind: "review"}); true`);
await until(async () => (await evaluate(`document.querySelectorAll("#review .card").length`)) === 1, 5);

await evaluate(`document.querySelector('#review [data-act="open pr"]').click(); true`);
check(await until(() => requests.some((r) => r.method === "POST"), 5, 100), "Open PR asks GitHub for a pull request");
const pr = requests.find((r) => r.method === "POST");
check(pr.body.head === "multigr8/fix-raft" && pr.body.base === "main" && pr.body.title === "Load 0",
      "of the session's branch into the default branch, titled for the session");
check(pr.body.body.includes("src/raft.lisp"), "listing what it changed");
check(pr.auth === "Bearer ghp_operator", "with the operator's token, which the session never sees");
check(await until(async () => (await evaluate(`document.querySelector("#review .card-pr")?.href`)) === "https://github.com/example/repo-0/pull/7", 5),
      "the card links the pull request, and offers Merge");

await evaluate(`document.querySelector('#review [data-act="merge"]').click(); true`);
await sleep(1000);
check(!requests.some((r) => r.method === "PUT"), "with CI failing, Merge doesn't ask GitHub to merge");
check((await evaluate(`document.querySelector("#toasts").textContent`)).includes("checks haven't passed"), "and says why");

ci = "success";
await evaluate(`document.querySelector('#review [data-act="merge"]').click(); true`);
check(await until(() => requests.some((r) => r.method === "PUT"), 5, 100), "with CI passing, Merge asks GitHub to merge");
check(requests.find((r) => r.method === "PUT").body.merge_method === "squash", "by squashing");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

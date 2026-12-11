// The agent's tools (multigr8-cub): multigr8-mcp, on stdio as an agent runs it,
// asks the GUI to set the session's status line, offer a file, show an image and
// ask a question; the user downloads the file, sees the image and answers.
//
//   node tests/agent-tools.mjs
//
// A GUI on the fake API, whose exec stands in for the session's container.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {spawn} from "node:child_process";
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const token = (name) => crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url");
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
const name = (await sessions()).find((s) => s.agent === "claude")?.name || (await sessions())[0].name;
const session = async () => (await sessions()).find((s) => s.name === name);
const post = (p, body) => fetch(`${it.base}${p}`, {method: "POST", body: JSON.stringify(body),
  headers: {Origin: it.base, "Content-Type": "application/json"}});

// The session's files, as its container has them.
const files = new Map();
it.fake.onExec(({command}) => {
  const [, , , what, file] = command;
  if (what === "size") return files.has(file) ? `${files.get(file).length}\n` : "";
  if (what === "cat") return files.get(file) || "";
  return "";
});

// multigr8-mcp, as the agent starts it.
const mcp = spawn("node", [path.join(import.meta.dirname, "..", "image", "bin", "multigr8-mcp")], {
  env: {...process.env, HOME: it.work, MULTIGR8_SESSION: name, MULTIGR8_HOOK_URL: it.hooks, MULTIGR8_HOOK_TOKEN: token(name)},
  stdio: ["pipe", "pipe", "inherit"]});
const waiting = new Map();
let out = "", next = 1;
mcp.stdout.setEncoding("utf8");
mcp.stdout.on("data", (chunk) => {
  out += chunk;
  for (let i; (i = out.indexOf("\n")) >= 0; out = out.slice(i + 1)) {
    const message = JSON.parse(out.slice(0, i));
    waiting.get(message.id)?.(message);
  }
});
const rpc = (method, params) => new Promise((resolve) => {
  const id = next++;
  waiting.set(id, resolve);
  mcp.stdin.write(JSON.stringify({jsonrpc: "2.0", id, method, params}) + "\n");
});
const call = async (tool, args) => (await rpc("tools/call", {name: tool, arguments: args})).result;

const init = await rpc("initialize", {protocolVersion: "2025-06-18", capabilities: {}, clientInfo: {name: "test"}});
check(init.result?.serverInfo?.name === "multigr8", "multigr8-mcp answers initialize");
const listed = (await rpc("tools/list", {})).result.tools.map((t) => t.name).sort();
check(JSON.stringify(listed) === JSON.stringify(["ask_user", "check_answer", "offer_file", "set_status", "show_image"]),
      `it offers the tools: ${listed}`);

// set_status
check(!(await call("set_status", {text: "running the tests", done: 3, total: 7})).isError, "set_status");
let s = await session();
check(s.toolStatus?.text === "running the tests" && s.toolStatus.done === 3 && s.toolStatus.total === 7,
      `the session says it: ${JSON.stringify(s.toolStatus)}`);
await call("set_status", {text: ""});
check((await session()).toolStatus === null, "an empty status clears it");

// offer_file: a file in the agent's container (here, on this machine for multigr8-mcp's check).
const local = path.join(it.work, "report.tar.gz");
const bytes = crypto.randomBytes(70000);
fs.writeFileSync(local, bytes);
files.set(local, bytes);
const offered = await call("offer_file", {path: local, note: "the nightly build"});
check(!offered.isError && /Offered/.test(offered.content[0].text), `offer_file: ${offered.content[0].text}`);
const shared = await (await fetch(`${it.base}/api/sessions/${name}/shared`)).json();
check(shared.length === 1 && shared[0].name === "report.tar.gz" && shared[0].note === "the nightly build", "the session lists it");
check((await session()).shared === 1, "and counts it");
const download = await fetch(`${it.base}/api/sessions/${name}/shared/${shared[0].id}`);
const got = Buffer.from(await download.arrayBuffer());
check(download.status === 200 && got.equals(bytes), `the user downloads it whole (${got.length} of ${bytes.length} bytes)`);
check(/attachment; filename="report.tar.gz"/.test(download.headers.get("content-disposition") || ""), "as an attachment");
check(download.headers.get("x-content-type-options") === "nosniff", "never sniffed");
const timeline = await (await fetch(`${it.base}/api/sessions/${name}/timeline`)).json();
check(timeline.some((e) => e.kind === "file" && e.ref === shared[0].id), "the timeline notes it, with its id");
check((await fetch(`${it.base}/api/sessions/${name}/shared/nosuchid`)).status === 404, "an id it never offered is not found");
check((await call("offer_file", {path: path.join(it.work, "missing")})).isError, "a file that isn't there is refused");

// show_image: a PNG is shown; anything else, whatever it is called, is not.
const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==", "base64");
const image = path.join(it.work, "plot.png");
fs.writeFileSync(image, png); files.set(image, png);
const fake = path.join(it.work, "evil.png");
fs.writeFileSync(fake, "<svg onload=alert(1)>"); files.set(fake, Buffer.from("<svg onload=alert(1)>"));
await call("show_image", {path: image, caption: "the placement"});
await call("show_image", {path: fake});
const [evil, plot] = await (await fetch(`${it.base}/api/sessions/${name}/shared`)).json();
const view = await fetch(`${it.base}/api/sessions/${name}/shared/${plot.id}/view`);
check(view.status === 200 && view.headers.get("content-type") === "image/png" &&
      Buffer.from(await view.arrayBuffer()).equals(png), "a PNG is shown as one");
check((await fetch(`${it.base}/api/sessions/${name}/shared/${evil.id}/view`)).status === 415, "SVG named .png is not shown");
check((await fetch(`${it.base}/api/sessions/${name}/shared/${shared[0].id}/view`)).status === 415, "nor is an offered file");

// ask_user: the session needs the user until they answer, and the agent hears it.
const asked = call("ask_user", {question: "Ship it to the lab?", options: ["Yes", "Not yet"], wait_seconds: 20});
check(await until(async () => (await session()).questions?.length === 1, 10), "the question reaches the session");
s = await session();
check(s.state === "needs-you", `and it needs the user: ${s.state}`);
check(JSON.stringify(s.questions[0].options) === JSON.stringify(["Yes", "Not yet"]), "with its options");
check((await post(`/api/sessions/${name}/questions/${s.questions[0].id}`, {answer: "Not yet"})).status === 200, "the user answers");
const answered = await asked;
check(answered.content[0].text === "The user answered: Not yet", `the agent hears it: ${answered.content[0].text}`);
s = await session();
check(s.questions.length === 0 && s.state !== "needs-you", `and it no longer needs the user: ${s.state}`);
const short = await call("ask_user", {question: "Still there?", wait_seconds: 1});
check(/check_answer with id "([a-z0-9]+)"/.test(short.content[0].text), "no answer in time says how to keep waiting");
const id = /id "([a-z0-9]+)"/.exec(short.content[0].text)[1];
const later = call("check_answer", {id, wait_seconds: 20});
await post(`/api/sessions/${name}/questions/${id}`, {answer: "yes"});
check((await later).content[0].text === "The user answered: yes", "check_answer gets the answer later");

// In the page: the question in the inbox, answered by its button; the timeline's
// image and download.
const chrome = await openChrome(it.work);
if (!chrome) console.log("SKIP: the page, without Chrome");
else {
  const {evaluate, cdp} = chrome;
  await cdp("Page.navigate", {url: it.base + "/"});
  await until(async () => (await evaluate("app.loaded && app.sessions.size")) === 2, 30);
  const pending = call("ask_user", {question: "Which board?", options: ["iCE40", "Gowin"], wait_seconds: 30});
  check(await until(async () => (await evaluate(`(() => { app.view = "wall"; app.selection = {kind: "inbox", key: ""}; renderRail();
    return document.querySelector('#inbox .card[data-name="${name}"] [data-option="2"]')?.textContent || ""; })()`)) === "Gowin · 2", 15),
        "the inbox card offers the agent's options, by number");
  check(/Which board\?/.test(await evaluate(`document.querySelector('#inbox .card[data-name="${name}"]').textContent`)),
        "and says its question");
  await evaluate(`document.querySelector('#inbox .card[data-name="${name}"] [data-option="2"]').click()`);
  check((await pending).content[0].text === "The user answered: Gowin", "its button answers the agent");
  await evaluate(`showTimeline(${JSON.stringify(name)})`);
  check(await until(async () => await evaluate(`[...document.querySelectorAll("#drawer-body img.shared-image")].some((i) => i.complete && i.naturalWidth === 1)`), 10),
        "the timeline shows the image");
  check(await evaluate(`document.querySelectorAll("#drawer-body .timeline a.shared-download").length`) >= 3,
        "and a Download link for what it handed over");
  check(await evaluate(`document.querySelectorAll("#drawer-body .timeline .shared span.muted").length`) === 1,
        "an image it can't show says so");
  chrome.close();
}

// What the hook port refuses.
const hook = (body, who = name) => fetch(`${it.hooks}/hook/${name}/mcp`, {method: "POST", body: JSON.stringify(body),
  headers: {Authorization: `Bearer ${token(who)}`, "Content-Type": "application/json"}});
const other = (await sessions()).find((x) => x.name !== name).name;
check((await hook({id: "abcdefgh12", tool: "set_status", args: {text: "x"}}, other)).status === 403, "another session's token is refused");
check((await hook({id: "abcdefgh12", tool: "offer_file", args: {path: "relative/file"}})).status === 400, "a relative path is refused");
check((await hook({id: "abcdefgh12", tool: "set_status", args: {text: "a\u001b[2Jb"}})).status === 400, "control characters are refused");
check((await hook({id: "abcdefgh12", tool: "ask_user", args: {question: "q", options: ["1", "2", "3", "4", "5", "6", "7"]}})).status === 400,
      "more than 6 options are refused");
check((await hook({id: "abcdefgh12", tool: "rm_rf", args: {}})).status === 400, "an unknown tool is refused");

mcp.kill();

// With no hook URL (a session on a cluster the GUI only reaches out to), the
// request is a line in the session's event file, and the answer a file the GUI
// writes back, here written as it would.
{
  const events = path.join(it.work, "events");
  const replies = path.join(it.work, "replies");
  fs.mkdirSync(replies);
  const offline = spawn("node", [path.join(import.meta.dirname, "..", "image", "bin", "multigr8-mcp")], {
    env: {...process.env, HOME: it.work, PATH: `${path.join(import.meta.dirname, "..", "image", "bin")}:${process.env.PATH}`,
          MULTIGR8_SESSION: name, MULTIGR8_HOOK_URL: "", MULTIGR8_HOOK_FILE: events, MULTIGR8_MCP_REPLIES: replies},
    stdio: ["pipe", "pipe", "inherit"]});
  let text = "";
  const answer = new Promise((resolve) => offline.stdout.on("data", (c) => { text += c; if (text.includes("\n")) resolve(JSON.parse(text)); }));
  offline.stdin.write(JSON.stringify({jsonrpc: "2.0", id: 1, method: "tools/call",
                                      params: {name: "set_status", arguments: {text: "offline"}}}) + "\n");
  check(await until(() => fs.existsSync(events) && fs.readFileSync(events, "utf8").includes(" mcp "), 10), "it appends an mcp line");
  const [stamp, state, body] = fs.readFileSync(events, "utf8").trim().split(" ");
  const request = JSON.parse(Buffer.from(body, "base64").toString());
  check(/^\d+$/.test(stamp) && state === "mcp" && request.tool === "set_status" && request.args.text === "offline",
        `the line is the GUI's to read: ${JSON.stringify(request)}`);
  fs.writeFileSync(path.join(replies, `${request.id}.json`), JSON.stringify({ok: true}));
  check(!(await answer).result.isError, "and it takes the GUI's answer from the file it writes");
  offline.kill();
}

await it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

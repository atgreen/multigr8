// End-to-end test of notifications: a session's hooks (on the hook port)
// change its state, open tabs get a notify event, and the webhook gets a
// post in ntfy's form. Run the GUI with MULTIGR8_HOOK_PORT=8081 and
// MULTIGR8_NOTIFY_URL=http://127.0.0.1:9999/multigr8.
//
//   node tests/e2e-notify.mjs [http://127.0.0.1:8080] [http://127.0.0.1:8081]
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";

const base = process.argv[2] || "http://127.0.0.1:8080";
const hooks = process.argv[3] || "http://127.0.0.1:8081";
const origin = new URL(base).origin;
const secret = (process.env.MULTIGR8_SECRET ||
  fs.readFileSync(`${process.env.MULTIGR8_DATA || ".dev-data"}/secret`, "utf8")).trim();
let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const token = (name) => crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url");

// The webhook.
const posts = [];
const receiver = http.createServer((request, response) => {
  let body = "";
  request.on("data", (c) => { body += c; });
  request.on("end", () => { posts.push({headers: request.headers, body}); response.end("ok"); });
}).listen(9999, "127.0.0.1");

// A tab's event stream.
const notes = [];
const events = await fetch(base + "/api/events");
(async () => {
  const reader = events.body.getReader();
  let buffer = "";
  for (;;) {
    const {value, done} = await reader.read().catch(() => ({done: true}));
    if (done) return;
    buffer += new TextDecoder().decode(value);
    let end;
    while ((end = buffer.indexOf("\n\n")) >= 0) {
      const block = buffer.slice(0, end);
      buffer = buffer.slice(end + 2);
      if (block.startsWith("event: notify")) notes.push(JSON.parse(block.split("\ndata: ")[1]));
    }
  }
})();

async function call(method, path, body) {
  const response = await fetch(base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: origin, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await response.text();
  return {status: response.status, data: text ? JSON.parse(text) : null};
}
const session = async (name) => (await call("GET", "/api/sessions")).data.find((s) => s.name === name);
async function until(predicate, seconds = 30) {
  for (let i = 0; i < seconds * 4; i++) { if (await predicate()) return true; await sleep(250); }
  return false;
}
async function hook(name, state, event) {
  const response = await fetch(`${hooks}/hook/${name}?state=${state}`, {
    method: "POST", headers: {Authorization: `Bearer ${token(name)}`, "Content-Type": "application/json"},
    body: event ? JSON.stringify(event) : "",
  });
  return response.status;
}

const name = (await call("POST", "/api/sessions", {agent: "claude", title: "Notify me"})).data.name;
check(await until(async () => (await session(name))?.phase === "Running", 180), "the session runs");

check(await hook(name, "needs-input", {hook_event_name: "Notification",
  message: "Claude needs your permission to use Bash"}) === 204, "the needs-input hook is taken on the hook port");
check(await until(async () => (await session(name))?.state === "needs-you"), "the session needs you");
check(await until(() => notes.some((n) => n.name === name && n.state === "needs-you")), "open tabs get a notify event");
check(await until(() => posts.some((p) => p.headers.title === "Notify me needs you")), "the webhook gets a post titled for the session");
const post = posts.find((p) => p.headers.title === "Notify me needs you");
check(post?.body === "Claude needs your permission to use Bash", `the post's body is the agent's message (${post?.body})`);
check(post?.headers.tags === "raising_hand", "the post is tagged for ntfy");

check(await hook(name, "working") === 204, "the working hook");
check(await until(async () => (await session(name))?.state === "working"), "the session works again");

check(await hook(name, "finished", {hook_event_name: "Stop"}) === 204, "the finished hook");
check(await until(async () => (await session(name))?.state === "finished"), "the session is finished");
check(await until(() => posts.some((p) => p.headers.title === "Notify me finished")), "the webhook hears it finished");

// The hook state is kept on the Pod, so a restarted GUI still knows it.
const pod = (await session(name));
check(pod.state === "finished", "state survives in the session list");

const before = posts.length;
check(await hook(name, "finished") === 204, "the same state again");
await sleep(2000);
check(posts.length === before, "no second notification for a state that didn't change");

check((await fetch(`${hooks}/api/sessions`)).status === 404, "the hook port serves no API");

await call("DELETE", `/api/sessions/${name}`);
receiver.close();
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

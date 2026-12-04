// A login is kept by itself (multigr8-ark): once the agent has logged in, in a
// session started to log it in, multigr8 stores the login for every session, with
// no Save to find, and offers to delete the login session. A login file older than
// the login stored, a session left from before, isn't kept over it.
//
//   node tests/logins-kept.mjs
//
// A GUI on the fake API, which stands in for gr8s's Gr8Run controller and for the
// login file in the session.
import {startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, env: {MULTIGR8_EGRESS: "gr8s", MULTIGR8_CREDENTIALS: "multigr8-credentials"}});
it.fake.secret("multigr8-credentials", {});
const file = (access, refresh) => JSON.stringify({auth_mode: "chatgpt", last_refresh: "2026-12-04T12:00:00Z",
                                                  tokens: {access_token: access, refresh_token: refresh, id_token: "x"}});
// The login file as the session has it: when it was written (Unix seconds), and what it holds.
let login = null;
it.fake.onExec((e) => {
  const command = e.command.join(" ");
  if (!login || !command.includes(".codex/auth.json")) return "";
  return command.includes("stat -c %Y") ? `${login.at}\n${login.text}` : login.text;
});
const call = async (method, path, body) => {
  const r = await fetch(it.base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await r.text();
  return {status: r.status, data: text ? JSON.parse(text) : null};
};
const codex = async () => (await call("GET", "/api/logins")).data.find((l) => l.agent === "codex");
const secret = async () => {
  const r = await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/secrets/multigr8-login-codex`);
  return r.ok ? (await r.json()).stringData : null;
};

// What browsers are told.
const told = [];
const stream = await fetch(`${it.base}/api/events`);
(async () => {
  const decoder = new TextDecoder();
  for await (const chunk of stream.body) {
    for (const block of decoder.decode(chunk).split("\n\n")) {
      if (block.startsWith("event: login-saved")) told.push(JSON.parse(block.split("\ndata: ")[1]));
    }
  }
})().catch(() => {});

const started = await call("POST", "/api/logins/codex/start");
check(started.status === 201, "a session starts to log codex in");
const session = started.data.session;
check(await until(async () => (await (await fetch(`${it.base}/api/sessions`)).json())
  .some((s) => s.name === session && s.phase === "Running"), 20), "and runs");
await new Promise((r) => setTimeout(r, 1000));
check((await codex()).stored === false, "nothing is kept before the agent has logged in");

login = {at: Math.floor(Date.now() / 1000), text: file("eyJ-REAL-ACCESS", "rt-REAL")};
check(await until(async () => (await codex()).stored === true, 45), "once it has, the login is kept, with no Save");
check((await secret())?.accessToken === "eyJ-REAL-ACCESS", "its tokens in multigr8-login-codex");
check(await until(() => told.some((t) => t.agent === "codex" && t.session === session), 5),
      "and the browser is told, to offer deleting the login session");

// A login file older than the login stored isn't kept over it.
login = {at: Math.floor(Date.now() / 1000) - 3600, text: file("eyJ-STALE", "rt-STALE")};
await new Promise((r) => setTimeout(r, 25000));
check((await secret())?.accessToken === "eyJ-REAL-ACCESS", "a stale login file doesn't replace the login stored");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// The Inbox (docs/prd.md, Phase 4): a card per session that needs you, cleared by
// keyboard alone, each action reaching the API.
//
//   node tests/inbox.mjs
//
// A GUI on the fake API, in headless Chrome: four questions, three failures, three
// stuck sessions.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 12, running: 12, env: {MULTIGR8_STUCK_SECONDS: "4"}});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hook = (name, state, body = "") => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST",
  body: typeof body === "string" ? body : JSON.stringify(body),
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const claude = (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.agent === "claude").map((s) => s.name);
const [questions, failed, stuck] = [claude.slice(0, 4), claude.slice(4, 7), claude.slice(7, 10)];
// The rest are left alone: a working report starts the stuck clock too.
for (const name of stuck) { await hook(name, "working"); await hook(name, "screen", `compiling ${name}...`); }
for (const name of questions) await hook(name, "needs-input", {message: `Shall I delete the old fixtures in ${name}?`});
for (const name of failed) await hook(name, "failed");
await sleep(5500);   // past the stuck threshold

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 12, 30);
await evaluate(`select({kind: "inbox"}); true`);
check(await until(async () => (await evaluate(`document.querySelectorAll("#inbox .card").length`)) === 10, 10),
      "the Inbox shows a card for each of the 10 that need you");
check((await evaluate(`document.querySelector("#inbox").textContent`)).includes("Shall I delete the old fixtures"),
      "a question card says what the agent asked");

const key = async (k) => {
  // Enter submits a form only with its text, a carriage return.
  await cdp("Input.dispatchKeyEvent", {type: "keyDown", key: k, text: k === "Enter" ? "\r" : k,
                                       code: k === "Enter" ? "Enter" : `Key${k.toUpperCase()}`,
                                       windowsVirtualKeyCode: k === "Enter" ? 13 : k.toUpperCase().charCodeAt(0)});
  await cdp("Input.dispatchKeyEvent", {type: "keyUp", key: k});
};
await evaluate(`document.activeElement?.blur(); true`);
for (let i = 0; i < 10; i++) {
  const focused = await evaluate(`(() => { const s = app.sessions.get(inbox.focus); return s && s.state; })()`);
  if (focused === "needs-you") {
    await key("r");
    await cdp("Input.insertText", {text: "Yes, go ahead."});
    await key("Enter");
  } else if (focused === "stuck") {
    await key("n");
  } else {
    await key("x");
  }
  await sleep(400);
}
check(await until(async () => (await evaluate(`document.querySelector("#inbox").textContent`)).includes("Nothing needs you"), 5),
      "ten keystroke answers later, nothing needs you");

const execs = it.fake.execs();
const typed = (name) => execs.some((e) => e.pod === name && e.command.includes("Yes, go ahead."));
check(questions.every(typed), "each question's reply was typed into its session");
check(stuck.every((name) => execs.some((e) => e.pod === name && e.command.includes("Enter"))), "each stuck session was nudged");
check((it.fake.stats()["delete pods"] || 0) >= failed.length, "each failed session was stopped");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

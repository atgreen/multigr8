// The Inbox goes straight to the session and what it waits on (multigr8-dmy.8): an
// approval opens with its Allow in view and focused, a failure on its Activity, a
// finished turn on its Changes; a card links to its changes and activity too.
//
//   node tests/inbox-decision.mjs
//
// A GUI on the fake API (100 sessions), in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100});
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const hook = (name, state, body = "") => fetch(`${it.hooks}/hook/${name}?state=${state}`, {method: "POST", body,
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
const claude = (await (await fetch(`${it.base}/api/sessions`)).json()).filter((s) => s.agent === "claude").map((s) => s.name);
const [asking, failing] = claude;
await hook(asking, "needs-input", JSON.stringify({message: "Which branch?"}));
await hook(failing, "failed", JSON.stringify({exit: 2}));

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Emulation.setDeviceMetricsOverride", {width: 1600, height: 1000, deviceScaleFactor: 1, mobile: false});
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);
const paneOf = (name) => `app.panes.find((p) => p.name === ${JSON.stringify(name)})?.element`;
const tabOf = (name) => evaluate(`${paneOf(name)}?.querySelector("[data-tab][aria-selected=true]")?.dataset.tab ?? null`);

// An approval: the page has one pending for the asking session.
await evaluate(`(() => { const s = app.sessions.get(${JSON.stringify(asking)});
  app.sessions.set(s.name, {...s, approvals: [{host: "pypi.org"}]}); select({kind: "inbox"}); })()`);
await until(async () => await evaluate(`!!document.querySelector('#inbox .card[data-name="${asking}"]')`), 5);
await evaluate(`document.querySelector('#inbox .card[data-name="${asking}"] [data-act="open"]').click(); true`);
check(await until(async () => await evaluate(`app.view === "panes" && !!${paneOf(asking)}`), 5), "Open goes to the session");
check(await tabOf(asking) === "terminal", "on its terminal");
check(await until(async () => await evaluate(`document.activeElement?.closest(".approvals") === ${paneOf(asking)}.querySelector(".approvals")
                                              && document.activeElement.textContent === "Allow"`), 3),
      "with the approval in view and Allow focused");
check(await evaluate(`${paneOf(asking)}.dataset.decision`) === "permission", "it knows what it opened for");

// A failure: its Activity, what led there.
await evaluate(`select({kind: "inbox"})`);
await until(async () => await evaluate(`!!document.querySelector('#inbox .card[data-name="${failing}"]')`), 5);
await evaluate(`document.querySelector('#inbox .card[data-name="${failing}"] [data-act="open"]').click(); true`);
check(await until(async () => (await tabOf(failing)) === "activity", 5), `a failure opens on its Activity (${await tabOf(failing)})`);

// A card's own links.
await evaluate(`select({kind: "inbox"})`);
await until(async () => await evaluate(`!!document.querySelector('#inbox .card[data-name="${asking}"] [data-act="changes"]')`), 5);
await evaluate(`document.querySelector('#inbox .card[data-name="${asking}"] [data-act="changes"]').click(); true`);
check(await until(async () => (await tabOf(asking)) === "changes", 5), "a card's Changes opens its changes");
await evaluate(`select({kind: "inbox"})`);
await until(async () => await evaluate(`!!document.querySelector('#inbox .card[data-name="${asking}"] [data-act="activity"]')`), 5);
await evaluate(`document.querySelector('#inbox .card[data-name="${asking}"] [data-act="activity"]').click(); true`);
check(await until(async () => (await tabOf(asking)) === "activity", 5), "and its Activity the events that led there");

// The Overview's Needs attention rows go the same way.
await evaluate(`select({kind: "view", key: "all"})`);
await until(async () => await evaluate(`!!document.querySelector('#needs-attention [data-attention="${failing}"]')`), 5);
await evaluate(`app.panes.forEach((p) => setPaneTab(p, "terminal")); document.querySelector('#needs-attention [data-attention="${failing}"] .attention-title').click(); true`);
check(await until(async () => (await tabOf(failing)) === "activity", 5), "a Needs attention row opens what it needs");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// Terminal sockets follow the panes: only a session on screen holds one, and a
// closed pane neither keeps nor remakes its socket (docs/prd.md, Phase 1).
//
//   node tests/terminals.mjs
//
// Runs a GUI against tests/fake-kube.mjs, where every attach fails at once, so
// an open pane keeps reconnecting (with backoff) and a leak shows as sockets
// made for a session no pane shows. In headless Chrome, with four panes, it
// opens 20 sessions in turn, then closes every pane. Needs google-chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 30});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;

// Every terminal socket the page makes: its session, and when it was made and closed.
await chrome.newDocument(`
  window.__sockets = [];
  const Native = WebSocket;
  window.WebSocket = class extends Native {
    constructor(url, ...rest) {
      super(url, ...rest);
      const match = /\\/ws\\/sessions\\/([^/]+)\\/terminal/.exec(url);
      if (match) {
        const entry = {name: decodeURIComponent(match[1]), made: performance.now(), closed: null};
        window.__sockets.push(entry);
        this.addEventListener("close", () => { entry.closed = performance.now(); });
      }
    }
  };`);
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 30, 30), "the page knows 30 sessions");
await evaluate("setLayout(4); true");

// The most sessions with a live socket at once, sampled while panes change.
let mostLive = 0;
let sampling = true;
const sampler = (async () => {
  while (sampling) {
    const live = await evaluate("new Set(__sockets.filter((s) => s.closed === null).map((s) => s.name)).size");
    mostLive = Math.max(mostLive, live ?? 0);
    await sleep(50);
  }
})();

const names = (await evaluate("[...app.sessions.keys()].sort()")).slice(0, 20);
for (const name of names) {
  await evaluate(`openInPane(${JSON.stringify(name)}); true`);
  await sleep(400);
}
await sleep(12000);   // past the reconnect backoff's 10 s cap
const shown = await evaluate("app.panes.map((p) => p.name)");
check(shown.length === 4, `four panes show sessions (${shown.join(", ")})`);
// The test means something only if panes did make sockets, and kept remaking them.
const made = await evaluate(`(() => {
  const per = {};
  for (const s of __sockets) per[s.name] = (per[s.name] || 0) + 1;
  return per;
})()`);
check(names.every((n) => made[n] >= 1), `every session opened made a socket (${Object.keys(made).length} sessions)`);
check(shown.every((n) => made[n] >= 2), `the panes still showing reconnected (${shown.map((n) => made[n]).join(", ")} sockets)`);
// Every attach fails here, so each retry should wait twice as long, 500 ms up to
// 10 s: about 6 tries in the 20 s a pane has been open, not one every 500 ms
// (multigr8-20k.8).
check(shown.every((n) => made[n] <= 8), `a terminal that can't attach backs off (${shown.map((n) => made[n]).join(", ")} tries; at most 8)`);
const strays = await evaluate(`(() => {
  const shown = new Set(app.panes.map((p) => p.name));
  return __sockets.filter((s) => !shown.has(s.name) && s.closed === null).map((s) => s.name);
})()`);
check(strays.length === 0, `no socket stays open for a session no pane shows${strays.length ? `: ${strays}` : ""}`);
const madeLate = await evaluate(`(() => {
  const shown = new Set(app.panes.map((p) => p.name));
  const cutoff = performance.now() - 10000;
  return __sockets.filter((s) => !shown.has(s.name) && s.made > cutoff).length;
})()`);
check(madeLate === 0, `no socket is made for a closed pane's session (${madeLate} in the last 10 s)`);
check(await evaluate("__sockets.filter((s) => s.closed === null).length") <= 4, "at most 4 sockets are open");

// Close every pane: everything stops.
await evaluate("while (app.panes.length) closePane(0); true");
const before = await evaluate("__sockets.length");
await sleep(12000);
sampling = false;
await sampler;
check(await evaluate("__sockets.filter((s) => s.closed === null).length") === 0, "with no panes, no socket is open");
check(await evaluate("__sockets.length") === before, "with no panes, no socket is made");
check(mostLive <= 4, `never more than 4 sessions had a socket at once (most: ${mostLive})`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

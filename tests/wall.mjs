// The wall (docs/prd.md, Phase 2): a mission's sessions as tiles, only the visible
// ones in the page, coloured by state as events arrive; a tile opens its terminal,
// and the bar's button goes back to the wall.
//
//   node tests/wall.mjs
//
// A GUI on the fake API with one mission of 100 sessions, in headless Chrome.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100, missions: 1});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
check(await until(async () => (await evaluate("app.sessions.size")) === 100, 30), "the page knows the 100 sessions");
await evaluate(`document.querySelector('#navigator [data-nav="mission:mission-0"]').click(); true`);
await sleep(300);

const tiles = await evaluate(`[...document.querySelectorAll("#session-list li")].map((li) => ({
  name: li.dataset.name, left: li.style.left, className: li.className}))`);
check(tiles.length > 0 && tiles.length < 100, `only the tiles in view are in the page (${tiles.length} of 100)`);
// A mission is a table of its work items, one a line (multigr8-dmy.9).
check(new Set(tiles.map((t) => t.left)).size === 1, `one item a line (${new Set(tiles.map((t) => t.left)).size} columns)`);
check(await evaluate(`!document.querySelector("#wall").hidden && document.querySelector("#workspace").hidden`),
      "the wall shows and the panes don't");
check(await evaluate(`document.querySelector("#list-head").textContent.startsWith("Mission: " + missionTitle("mission-0") + " · 100")`),
      "the wall says what it shows");

// A state change recolours its tile.
const target = tiles.map((t) => t.name).find((n) => n.endsWith("0001")) || tiles[0].name;
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
await fetch(`${it.hooks}/hook/${target}?state=needs-input`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${target}`).digest("base64url")}`}});
check(await until(async () => (await evaluate(`document.querySelector('li[data-name="${target}"]')?.className || ""`))
                                .includes("state-needs-you"), 3, 50), "a tile turns to needs-you when its session does");

// Scrolling brings other tiles in.
await evaluate(`document.querySelector("#wall").scrollTop = 100000; true`);
await sleep(200);
const later = await evaluate(`[...document.querySelectorAll("#session-list li")].map((li) => li.dataset.name)`);
check(later.some((n) => !tiles.some((t) => t.name === n)), "scrolling brings other tiles in");
await evaluate(`document.querySelector("#wall").scrollTop = 0; true`);
await sleep(200);

// A tile opens its terminal; the bar's button goes back to the wall.
const box = JSON.parse(await evaluate(`JSON.stringify(document.querySelector('li[data-name="${target}"]').getBoundingClientRect())`));
for (const type of ["mousePressed", "mouseReleased"]) {
  await cdp("Input.dispatchMouseEvent", {type, x: box.left + 60, y: box.top + 30, button: "left", clickCount: 1});
}
await sleep(400);
check(await evaluate(`app.view === "panes" && app.panes[0]?.name === "${target}"`), "clicking a tile opens its terminal");
check(await evaluate(`document.querySelector("#wall").hidden && !document.querySelector("#workspace").hidden`),
      "and the panes show in place of the wall");
// The bar's switch: Overview and Workspace (multigr8-dmy.4).
check(await evaluate(`$("#view-toggle").getAttribute("aria-pressed") === "true" && $("#view-toggle").textContent === "Workspace · 1"`),
      "the switch shows the Workspace, with one session open");
await evaluate(`document.querySelector("#show-overview").click(); true`);
await sleep(200);
check(await evaluate(`app.view === "wall" && $("#show-overview").getAttribute("aria-pressed") === "true" && $("#view-toggle").textContent === "Workspace · 1"`),
      "and back: the Overview, with the Workspace one click away");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

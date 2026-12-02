// The main navigation (multigr8-dmy.4): Sessions, Missions, Inbox and Review in the
// bar; an Overview/Workspace switch with the split controls inside the Workspace;
// New session the primary action; health, capacity, settings and logging out in a
// menu; and a pane's Stop and Delete in its own menu, Review in front.
//
//   node tests/navigation.mjs
//
// A GUI on the fake API (100 sessions, 3 missions), in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 100, running: 100, missions: 3});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); it.stop(); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.loaded")) === true, 30);

const current = () => evaluate(`document.querySelector("[data-main][aria-current=page]")?.dataset.main ?? null`);
const go = async (where) => {
  await evaluate(`document.querySelector('[data-main="${where}"]').click(); true`);
  await until(async () => (await current()) === where, 3);
  await sleep(100);
};

// The bar: four places, the switch, and New session as the one primary button.
check(await evaluate(`[...document.querySelectorAll("[data-main]")].map((b) => b.dataset.main).join()`) === "sessions,missions,inbox,review",
      "the bar names Sessions, Missions, Inbox and Review");
check(await evaluate(`[...document.querySelectorAll(".bar button.primary")].map((b) => b.id).join()`) === "new-session",
      "New session is the bar's primary action");
check(await evaluate(`!!$("#new-mission") && $("#new-mission").getBoundingClientRect().width > 0`), "New mission is one click away");
for (const id of ["health", "capacity", "settings", "notify-toggle"]) {
  check(await evaluate(`$("#${id}").closest("#more-menu") !== null && !$("#${id}").checkVisibility()`),
        `${id} is in the More menu, out of the bar`);
}
check(await evaluate(`$(".logout").closest("#more-menu") !== null`), "and so is logging out");
await evaluate(`$("#more").click(); true`);
check(await until(async () => await evaluate(`$("#health").checkVisibility()`), 3), "More opens the menu");
await evaluate(`document.querySelector("#wall").click(); true`);
check(await until(async () => await evaluate(`!$("#more-menu").open`), 3), "and a click elsewhere closes it");

// Each place.
await go("sessions");
check(await current() === "sessions" && await evaluate(`app.selection.kind === "view" && app.view === "wall"`), "Sessions: every session, as the Overview");
await go("inbox");
check(await current() === "inbox" && await evaluate(`app.selection.kind === "inbox" && !$("#inbox").hidden`), "Inbox: what needs you");
await go("review");
check(await current() === "review" && await evaluate(`app.selection.kind === "review"`), "Review: finished work");
await go("missions");
check(await current() === "missions" && await evaluate(`!$("#missions-index").hidden && $("#session-list").hidden`), "Missions: the missions page");
const listed = await evaluate(`[...document.querySelectorAll("#missions-index [data-mission]")].map((e) => e.dataset.mission)`);
check(listed.length === 3 && new Set(listed).size === 3, `each mission once (${listed.length})`);
check(await evaluate(`$("#list-head").textContent.startsWith("Missions · 3") && $("#select-all").hidden`), `headed by how many (${await evaluate(`$("#list-head").textContent`)})`);
check(await evaluate(`[...document.querySelectorAll("#missions-index li")].every((li) => li.querySelector(".phase") && li.querySelector(".mission-progress") && li.querySelector(".missions-counts"))`),
      "each with its state, progress and counts");
await evaluate(`document.querySelector("#missions-index [data-mission]").click(); true`);
check(await until(async () => await evaluate(`app.selection.kind === "mission"`), 3) && await current() === "missions",
      "a mission opens it, still under Missions");

// The Overview/Workspace switch, and the split controls in the Workspace.
await go("sessions");
check(await evaluate(`$("#view-toggle").disabled && $("#view-toggle").textContent === "Workspace"`), "with nothing open, Workspace waits");
check(await evaluate(`$(".layout").closest("#workspace") !== null`), "the split controls are in the Workspace");
const name = await evaluate(`railOrder()[0]`);
await evaluate(`openInPane(${JSON.stringify(name)})`);
check(await until(async () => await evaluate(`app.view === "panes" && !$("#workspace").hidden && $("#view-toggle").getAttribute("aria-pressed") === "true"`), 5),
      "opening a session shows the Workspace");
check(await evaluate(`$("#view-toggle").textContent === "Workspace · 1" && $("#workspace-head").textContent === "1 session open"`), "which says what is open");
await evaluate(`$("#show-overview").click(); true`);
check(await evaluate(`app.view === "wall" && $("#workspace").hidden && !$("#wall").hidden`), "Overview goes back");
await evaluate(`$("#view-toggle").click(); true`);
check(await evaluate(`app.view === "panes"`), "and Workspace returns");

// A pane: Review in front, Stop/Start/Delete in its menu.
const pane = `document.querySelector(".pane")`;
check(await evaluate(`${pane}.querySelector('[data-action="review"]').closest(".pane-menu") === null`), "a pane's Review is in front");
for (const action of ["stop", "start", "delete"]) {
  check(await evaluate(`${pane}.querySelector('[data-action="${action}"]').closest(".pane-menu") !== null`), `its ${action} is in its menu`);
}
await evaluate(`${pane}.querySelector(".pane-menu summary").click(); true`);
check(await until(async () => await evaluate(`${pane}.querySelector('[data-action="stop"]').checkVisibility()`), 3), "the menu opens");
await evaluate(`document.dispatchEvent(new KeyboardEvent("keydown", {key: "Escape"})); true`);
check(await until(async () => await evaluate(`!${pane}.querySelector(".pane-menu").open`), 3), "and Escape closes it");

chrome.close();
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

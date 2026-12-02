// Settings (the gear): credentials, logins and passkeys without knowing the palette,
// and a button for the palette itself; nothing pushes the header past a phone.
//
//   node tests/settings.mjs
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2, env: {MULTIGR8_EGRESS: "gr8s"}});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 2, 30);

// Settings is in the header's More menu (multigr8-dmy.4).
check(await evaluate(`$("#more").getBoundingClientRect().width > 0`), "the header has a More menu");
await evaluate(`$("#more").click(); true`);
check(await until(async () => await evaluate(`$("#settings").getBoundingClientRect().width > 0`), 3), "with Settings in it");
await evaluate(`$("#settings").click(); true`);
check(await until(async () => (await evaluate(`$("#drawer").open && $("#drawer-title").textContent`)) === "Settings", 5), "which opens Settings");
const text = await evaluate(`$("#drawer-body").textContent`);
check(text.includes("Credentials") && text.includes("Logins") && text.includes("Passkeys"), "with Credentials, Logins and Passkeys");
check(await until(async () => (await evaluate(`!!document.querySelector('[data-login="claude"] button')`)), 5), "and Log in once for claude");
await evaluate(`[...document.querySelectorAll("#drawer-body button")].find((b) => b.textContent === "Credentials…").click(); true`);
check(await until(async () => (await evaluate(`$("#drawer-title").textContent`)) === "Credentials", 5), "Credentials… opens the credentials page");
await evaluate(`$("#drawer").close(); $("#palette-button").click(); true`);
check(await until(async () => (await evaluate(`$("#palette").open`)), 5), "the ⌘K button opens the palette");
await evaluate(`$("#palette").close(); true`);

await cdp("Emulation.setDeviceMetricsOverride", {width: 390, height: 800, deviceScaleFactor: 2, mobile: true});
await new Promise((r) => setTimeout(r, 300));
check(await evaluate(`document.documentElement.scrollWidth <= 390`), `no sideways scroll on a phone (${await evaluate("document.documentElement.scrollWidth")})`);
check(await evaluate(`$("#more").getBoundingClientRect().right <= 390`), "and the More menu is on screen");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

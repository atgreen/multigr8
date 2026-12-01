// Password login in a real browser: the login page's form logs in, a wrong
// password doesn't, and the GUI's pages send no referrer to other sites.
//
//   node tests/login.mjs
//
// A GUI on the fake API with a password, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1, password: "correct horse"});
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
const at = () => evaluate("location.pathname + location.search");
const login = async (password) => {
  await cdp("Page.navigate", {url: it.base + "/"});
  await until(async () => (await at()).startsWith("/static/login.html"), 10);
  await evaluate(`document.querySelector("[name=password]").value = ${JSON.stringify(password)};
    document.querySelector(".login-form").submit(); true`);
};
await login("wrong");
check(await until(async () => (await at()) === "/static/login.html?failed=1", 40), "a wrong password is refused");
await login("correct horse");
check(await until(async () => (await at()) === "/" && (await evaluate("app?.sessions?.size")) === 1, 40),
      "the password logs in, from the login page's own form");
const policy = (await fetch(it.base + "/static/login.html")).headers.get("referrer-policy");
check(policy === "same-origin", `no referrer goes to other sites (Referrer-Policy: ${policy})`);

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

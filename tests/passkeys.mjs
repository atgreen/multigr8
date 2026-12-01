// Passkeys (multigr8-uss): logged in with the password, the palette's Add a passkey
// keeps one (signed, in the cluster); logged out, Sign in with a passkey logs in.
// A stored list not signed by the GUI counts for nothing, and a login from another
// origin is refused.
//
//   node tests/passkeys.mjs
//
// A GUI on the fake API with a password, in headless Chrome with a virtual
// authenticator. WebAuthn won't use an IP address, so the page is on localhost.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 1, running: 1, password: "correct horse"});
const base = it.base.replace("127.0.0.1", "localhost");
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("WebAuthn.enable", {});
await cdp("WebAuthn.addVirtualAuthenticator", {options: {protocol: "ctap2", transport: "internal", hasResidentKey: true,
  hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true}});

const at = () => evaluate("location.pathname");
await cdp("Page.navigate", {url: base + "/"});
check(await until(async () => (await at()) === "/static/login.html", 10), "the GUI asks for a login");
await evaluate(`document.querySelector("[name=password]").value = "correct horse"; document.querySelector(".login-form").submit(); true`);
check(await until(async () => (await at()) === "/" && (await evaluate("app?.sessions?.size")) === 1, 15), "the password logs in");

await evaluate(`window.prompt = () => "laptop"; addPasskey(); true`);
const configMap = `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/configmaps/multigr8-passkeys`;
check(await until(async () => {
  const r = await fetch(configMap);
  return r.ok && JSON.parse((await r.json()).data.credentials).length === 1;
}, 10), "Add a passkey keeps one, in the cluster");
const stored = (await (await fetch(configMap)).json()).data;
check(stored.mac && JSON.parse(stored.credentials)[0].name === "laptop", "signed by the GUI, with its name");

await cdp("Network.clearBrowserCookies", {});
await cdp("Page.navigate", {url: base + "/"});
await until(async () => (await at()) === "/static/login.html", 10);
check(await until(async () => await evaluate(`!document.querySelector("#passkey-login").hidden`), 5), "the login page offers a passkey");
await evaluate(`document.querySelector("#passkey-login").click(); true`);
check(await until(async () => (await at()) === "/" && (await evaluate("app?.sessions?.size")) === 1, 15),
      "and the passkey logs in, without the password");

// Another origin may not use it.
const foreign = await fetch(`${it.base}/login/passkey/options`, {method: "POST", headers: {Origin: "http://evil.example"}});
check(foreign.status === 403, "a passkey login from another origin is refused");

// A list someone else wrote counts for nothing.
await fetch(configMap, {method: "PATCH", headers: {"Content-Type": "application/merge-patch+json"},
  body: JSON.stringify({data: {mac: "forged"}})});
await cdp("Network.clearBrowserCookies", {});
await cdp("Page.navigate", {url: base + "/static/login.html"});
await until(async () => await evaluate(`!document.querySelector("#passkey-login").hidden`), 5);
await evaluate(`document.querySelector("#passkey-login").click(); true`);
await sleep(3000);
check((await at()) === "/static/login.html" && (await evaluate(`document.querySelector("#login-error").textContent`)).length > 0,
      "a stored list not signed by the GUI signs no one in");

chrome.close();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// Credentials (multigr8-k2a): the operator sets a GitHub token in the browser once;
// it goes into the credentials Secret and never comes back out, and a new session's
// Pod holds only the stand-in gr8s publishes for it. Remove takes it away.
//
//   node tests/credentials.mjs
//
// A GUI on the fake API (no MULTIGR8_CREDENTIALS: the development default), with
// gr8s egress, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };
const SECRET = "github_pat_BROWSERSECRET0123456789";

const it = await startGuiOnFake({sessions: 0, env: {MULTIGR8_EGRESS: "gr8s"}});
const api = (path) => `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/${path}`;
const runs = (name) => `${it.fake.url}/apis/gr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/gr8runs/${name}`;
const get = async (url) => { const r = await fetch(url); return r.ok ? r.json() : null; };

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("typeof app")) === "object", 30);
const opened = await evaluate(`(async () => {
  openPalette(); await new Promise((r) => setTimeout(r, 500));
  const i = palette.shown.findIndex((x) => x.label === "Credentials…");
  if (i < 0) { $("#palette").close(); return false; }
  runPalette(i); return true;
})()`);
check(opened, "the palette offers Credentials…");
check(await until(async () => !!(await evaluate(`!!$(".credential-form")`)), 5), "which shows a form to set a token");
check((await evaluate(`$("#drawer-body").textContent`)).includes("None set yet"), "and nothing set yet");
await evaluate(`(() => { const f = $(".credential-form"); f.token.value = ${JSON.stringify(SECRET)};
  f.dispatchEvent(new Event("submit", {cancelable: true})); return true; })()`);
check(await until(async () => !!(await get(api("secrets/multigr8-credentials")))?.data?.["git-github.com"], 5),
      "Save writes it to the credentials Secret");
const secret = await get(api("secrets/multigr8-credentials"));
check(Buffer.from(secret.data["git-github.com"], "base64").toString() === SECRET, "as the token given");
check(await until(async () => (await evaluate(`$("#drawer-body").textContent`)).includes("GitHub"), 5), "the page lists it as GitHub");
const page = await evaluate(`document.documentElement.outerHTML + [...document.querySelectorAll("input")].map((i) => i.value).join(" ")`);
check(!page.includes("BROWSERSECRET"), "and the token is nowhere on the page, nor in its fields");
const listed = await (await fetch(`${it.base}/api/credentials`)).text();
check(!listed.includes("BROWSERSECRET") && !listed.includes(secret.data["git-github.com"]), "nor in what the API answers");

// A new session gets a stand-in for it.
const made = await (await fetch(`${it.base}/api/sessions`, {method: "POST", headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({agent: "bash", title: "Pushes", repo: "https://github.com/atgreen/cl-tuition"})})).json();
check(await until(async () => !!(await get(api(`pods/${made.name}`))), 15), "a new session starts");
const run = await get(runs(made.name));
check((run?.spec.policy.credentials || []).some((c) => c.secretRef?.name.startsWith(`${made.name}-git-github.com-`)), "its Gr8Run names the token's Secret");
const pod = await get(api(`pods/${made.name}`));
const env = Object.fromEntries(pod.spec.containers[0].env.map((e) => [e.name, e.value]));
check(/^gr8_[0-9a-f]{32}$/.test(env.GIT_TOKEN || "") && env.GH_TOKEN === env.GIT_TOKEN, "GIT_TOKEN and GH_TOKEN are its stand-in");
check(!JSON.stringify(pod).includes("BROWSERSECRET"), "and the Pod never holds the token");

// Remove.
await evaluate(`window.confirm = () => true; $('[data-credential="git-github.com"] button').click(); true`);
check(await until(async () => !(await get(api("secrets/multigr8-credentials")))?.data?.["git-github.com"], 5), "Remove takes it out of the Secret");
check(await until(async () => (await evaluate(`$("#drawer-body").textContent`)).includes("None set yet"), 5), "and off the page");

// A refused key is shown as ignored, and a bad one is refused.
const bad = await fetch(`${it.base}/api/credentials/whatever`, {method: "PUT", headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({token: "x"})});
check(bad.status === 400, `a credential multigr8 doesn't set is refused (${bad.status})`);

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

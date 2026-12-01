// Logging in once (multigr8-dfw): a session started to log claude in; Save keeps its
// login in a Secret gr8s refreshes, and its file, with placeholders for the tokens,
// for later sessions, whose Gr8Runs name the login and whose Pods never hold a
// token. Forget undoes it.
//
//   node tests/logins.mjs
//
// A GUI on the fake API, which stands in for gr8s's Gr8Run controller and for the
// login file in the session, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, env: {MULTIGR8_EGRESS: "gr8s", MULTIGR8_CREDENTIALS: "multigr8-credentials"}});
it.fake.secret("multigr8-credentials", {"claude-oauth-token": "sk-ant-oat01-SETUPTOKEN"});
const REAL = JSON.stringify({claudeAiOauth: {accessToken: "sk-ant-oat01-REAL", refreshToken: "sk-ant-ort01-REAL",
                                             expiresAt: 1900000000000, scopes: ["user:inference"], subscriptionType: "max"}});
it.fake.onExec((e) => (e.command.join(" ").includes("cat /home/agent/.claude/.credentials.json") ? REAL : ""));
const api = (path) => `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/${path}`;
const runs = (name) => `${it.fake.url}/apis/gr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/gr8runs/${name}`;
const get = async (url) => { const r = await fetch(url); return r.ok ? r.json() : null; };
const call = async (method, path, body) => {
  const r = await fetch(it.base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await r.text();
  return {status: r.status, data: text ? JSON.parse(text) : null};
};
const claude = async () => (await call("GET", "/api/logins")).data.find((l) => l.agent === "claude");

check((await claude())?.stored === false && (await claude()).available === true, "claude's login isn't stored yet, and can be");

// The browser's way in: the palette.
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("typeof app")) === "object", 30);
const choose = (label) => evaluate(`(async () => {
  openPalette(); await new Promise((r) => setTimeout(r, 800)); palette.items = paletteItems(); renderPalette();
  const i = palette.shown.findIndex((x) => x.label === ${JSON.stringify(label)});
  if (i < 0) { $("#palette").close(); return palette.shown.map((x) => x.label).join(" | "); }
  runPalette(i); return true;
})()`);
check((await choose("Log in to claude once")) === true, "the palette offers Log in to claude once");
const loginSession = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.login === "claude");
check(await until(async () => !!(await loginSession()), 10), "which starts a session to log in in");
const session = (await loginSession()).name;
const loginRun = await get(runs(session));
check(!JSON.stringify(loginRun?.spec.policy.credentials || []).includes('"login"'), "the login session itself uses no stored login");

check(await until(async () => (await evaluate(`app.sessions.get(${JSON.stringify(session)})?.login`)) === "claude", 10),
      "the browser knows it is a login session");
await evaluate(`showView("panes"); openInPane(${JSON.stringify(session)}); true`);
check((await choose("Save this session's login")) === true, "the palette offers Save this session's login for it");
check(await until(async () => (await claude()).stored === true, 10), "Save stores claude's login");

const secret = await get(api("secrets/multigr8-login-claude"));
check(secret?.stringData?.accessToken === "sk-ant-oat01-REAL" && secret.stringData.refreshToken === "sk-ant-ort01-REAL" &&
      secret.stringData.expiresAt === "1900000000000", "its tokens are in multigr8-login-claude, shaped as gr8 --login keeps them");
const files = (await get(api("configmaps/multigr8-logins")))?.data;
check(files?.claude && !files.claude.includes("REAL") && JSON.parse(files.claude).claudeAiOauth.accessToken === "gr8s-injected" &&
      JSON.parse(files.claude).claudeAiOauth.subscriptionType === "max", "its file is kept with placeholders, and nothing secret");

// A later claude session shares it.
const made = await call("POST", "/api/sessions", {agent: "claude", title: "Uses the login", repo: ""});
const name = made.data?.name;
check(await until(async () => !!(await get(api(`pods/${name}`))), 15), "a new claude session starts");
const run = await get(runs(name));
const credentials = run?.spec.policy.credentials || [];
check(credentials.length === 1 && credentials[0].login === "claude" && credentials[0].secretRef.name === "multigr8-login-claude",
      `its Gr8Run names the stored login, not the setup token (${JSON.stringify(credentials)})`);
const pod = await get(api(`pods/${name}`));
const env = Object.fromEntries(pod.spec.containers[0].env.map((e) => [e.name, e.value]));
check(env.MULTIGR8_LOGIN_PATH === ".claude/.credentials.json" && env.MULTIGR8_LOGIN_FILE?.includes("gr8s-injected"),
      "its Pod starts with the placeholder file");
check(!JSON.stringify(pod).includes("REAL") && !JSON.stringify(pod).includes("SETUPTOKEN") && !("CLAUDE_CODE_OAUTH_TOKEN" in env),
      "and holds no token at all");

// Forget it: sessions are on their own again.
check((await choose("Forget claude's stored login")) === true, "the palette offers to forget it");
check(await until(async () => (await claude()).stored === false, 10), "Forget removes it");
check(!(await get(api("secrets/multigr8-login-claude"))), "with its Secret");
const after = (await call("POST", "/api/sessions", {agent: "claude", title: "On its own", repo: ""})).data.name;
check(await until(async () => !!(await get(runs(after))), 15) &&
      !JSON.stringify((await get(runs(after))).spec.policy.credentials).includes('"login"'), "a later session names no login");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

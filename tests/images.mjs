// Sessions start from an image (docs/prd.md, Phase 11; multigr8-kdw.4): the one the
// New session dialog names, else the project's default, else the GUI's; a mission's
// sessions start from its image; the claim keeps the digest the Pod ran.
//
//   node tests/images.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0, env: {MULTIGR8_IMAGE: "registry.example/multigr8-agent:1"}});
const ns = it.fake.namespace;
const pod = async (name) => { const r = await fetch(`${it.fake.url}/api/v1/namespaces/${ns}/pods/${name}`); return r.ok ? r.json() : null; };
const session = async (name) => (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.name === name);

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("typeof app")) === "object", 30);

// The dialog's image.
await evaluate(`$("#new-session").click(); true`);
await until(async () => (await evaluate(`$("#new-dialog").open`)), 5);
await evaluate(`(() => { const f = $("#new-dialog form"); f.agent.value = "bash"; f.title.value = "Own image";
  f.image.value = "registry.example/tools/sbcl:2"; f.requestSubmit($("#create-button")); return true; })()`);
const own = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.title === "Own image");
check(await until(async () => !!(await own()), 10), "New session with an image");
const ownName = (await own()).name;
check(await until(async () => (await pod(ownName))?.spec.containers[0].image === "registry.example/tools/sbcl:2", 10),
      "its Pod starts from that image");
check(await until(async () => /^registry\.example\/tools\/sbcl@sha256:[0-9a-f]{64}$/.test((await session(ownName))?.imageDigest || ""), 10),
      `and the session keeps the digest it ran (${(await session(ownName))?.imageDigest})`);
const claim = await (await fetch(`${it.fake.url}/api/v1/namespaces/${ns}/persistentvolumeclaims/${ownName}`)).json();
check(claim.metadata.annotations["multigr8.gr8s.io/image-digest"] === (await session(ownName)).imageDigest, "on its claim");

// None named: the project's default, else the GUI's.
const call = (method, path, body) => fetch(it.base + path, {method, body: JSON.stringify(body),
  headers: {Origin: it.base, "Content-Type": "application/json"}}).then((r) => r.json());
const plain = await call("POST", "/api/sessions", {agent: "bash", title: "Default", repo: ""});
check(await until(async () => (await pod(plain.name))?.spec.containers[0].image === "registry.example/multigr8-agent:1", 10),
      "with none, the GUI's default");
await call("POST", "/api/projects", {name: "tooling", title: "Tooling"});
await until(async () => (await (await fetch(`${it.base}/api/projects`)).json()).some((p) => p.name === "tooling"), 5);
await fetch(`${it.fake.url}/apis/multigr8.gr8s.io/v1alpha1/namespaces/${ns}/projects/tooling`, {method: "PATCH",
  headers: {"Content-Type": "application/merge-patch+json"}, body: JSON.stringify({spec: {image: "registry.example/tooling/dev:5"}})});
await new Promise((r) => setTimeout(r, 500));
const inProject = await call("POST", "/api/sessions", {agent: "bash", title: "In project", repo: "", project: "tooling"});
check(await until(async () => (await pod(inProject.name))?.spec.containers[0].image === "registry.example/tooling/dev:5", 10),
      "in a project with a default image, that image");

// A mission's image reaches its sessions.
const mission = await call("POST", "/api/missions", {brief: "Do it.", strategy: "solo", agent: "bash", repo: "", image: "registry.example/m/img:7"});
const ofMission = async () => (await (await fetch(`${it.base}/api/sessions`)).json()).find((s) => s.mission === mission.name);
check(await until(async () => !!(await ofMission()) && (await pod((await ofMission()).name))?.spec.containers[0].image === "registry.example/m/img:7", 15),
      "a mission's session starts from the mission's image");

// A bad reference is refused.
const bad = await fetch(`${it.base}/api/sessions`, {method: "POST", headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({agent: "bash", image: "not an image"})});
check(bad.status === 400, "an image that isn't a reference is refused");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

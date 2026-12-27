// SSH servers: the operator sets a server's key and known_hosts once, for every
// session or only some projects' sessions; it goes into the credentials Secret and
// never comes back out. A session it is for gets an sshKey credential in its
// Gr8Run, naming a Secret, and is told the server; the Pod never holds the key.
//
//   node tests/ssh.mjs
//
// A GUI on the fake API, with gr8s egress, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };
const KEY = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmVTSFNFQ1JFVEtFWQ==\n-----END OPENSSH PRIVATE KEY-----";
const KNOWN = (host, port) => `${port === 22 ? host : `[${host}]:${port}`} ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample`;

const it = await startGuiOnFake({sessions: 0, env: {MULTIGR8_EGRESS: "gr8s"}});
const api = (path) => `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/${path}`;
const runs = (name) => `${it.fake.url}/apis/gr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/gr8runs/${name}`;
const get = async (url) => { const r = await fetch(url); return r.ok ? r.json() : null; };
const post = (path, body, method = "POST") => fetch(`${it.base}${path}`, {method,
  headers: {Origin: it.base, "Content-Type": "application/json"}, body: JSON.stringify(body)});

// A project for the second server to be kept to.
check((await post("/api/projects", {name: "web", title: "Web"})).status === 201, "a project, web");
check(await until(async () => (await (await fetch(`${it.base}/api/projects`)).json()).some((p) => p.name === "web" && p.phase === "Active"), 10),
      "which becomes Active");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("typeof app === 'object' && app.projects.has('web')")) === true, 30);
await evaluate(`showCredentials(); true`);
check(await until(async () => !!(await evaluate(`!!$(".ssh-form")`)), 5), "Credentials has a form for SSH servers");
check((await evaluate(`$("#drawer-body").textContent`)).includes("No SSH servers yet"), "and none set yet");

const fill = (host, port, scope) => evaluate(`(() => {
  const f = $(".ssh-form");
  f.querySelector("[name=ssh-host]").value = ${JSON.stringify(host)};
  f.querySelector("[name=ssh-port]").value = ${JSON.stringify(port === 22 ? "" : String(port))};
  f.querySelector("[name=ssh-user]").value = "deploy";
  f.querySelector("[name=ssh-key]").value = ${JSON.stringify(KEY)};
  f.querySelector("[name=ssh-known-hosts]").value = ${JSON.stringify(KNOWN(host, port))};
  ${scope ? `f.querySelector("[value=projects]").checked = true;
  for (const b of f.querySelectorAll("[name=ssh-project]")) b.checked = b.value === ${JSON.stringify(scope)};` : ""}
  f.dispatchEvent(new Event("submit", {cancelable: true})); return true; })()`);

const secretHas = async (key) => !!(await get(api("secrets/multigr8-credentials")))?.data?.[key];
await fill("everyone.example.com", 22, null);
check(await until(() => secretHas("ssh-everyone.example.com"), 5), "Save writes a server for every session to the credentials Secret");
await until(async () => !!(await evaluate(`!!$('[data-credential="ssh-everyone.example.com"]')`)), 5);
const projectName = "web";
check(await evaluate(`!!$('.ssh-form [name=ssh-project][value="web"]')`), "the form offers project web");
await fill("web.example.com", 2222, projectName);
check(await until(() => secretHas("ssh-web.example.com"), 5), `and one for project ${projectName} alone`);
const secret = await get(api("secrets/multigr8-credentials"));
check(Buffer.from(secret.data["ssh-web.example.com"], "base64").toString().startsWith("-----BEGIN OPENSSH"), "as the key given");
const settings = JSON.parse(secret.metadata.annotations["multigr8.gr8s.io/ssh-web.example.com"]);
check(settings.port === 2222 && settings.user === "deploy" && JSON.stringify(settings.projects) === JSON.stringify([projectName]),
      "with its port, user and project beside it");
check(await until(async () => (await evaluate(`$("#drawer-body").textContent`)).includes(`projects ${projectName}`), 5),
      "the page lists it as for that project");
const page = await evaluate(`document.documentElement.outerHTML + [...document.querySelectorAll("input, textarea")].map((i) => i.value).join(" ")`);
check(!page.includes("U0hTRUNSRVRLRVk") && !page.includes("SHSECRETKEY"), "and the key is nowhere on the page, nor in its fields");
const listed = await (await fetch(`${it.base}/api/credentials`)).text();
check(!listed.includes("b3BlbnNzaC1rZXktdjEAAAAABG5vbmVTSFNFQ1JFVEtFWQ") && !listed.includes(secret.data["ssh-web.example.com"]),
      "nor in what the API answers");

// A bad one is refused, saying why.
const unknown = await post("/api/ssh/other.example.com", {key: KEY, knownHosts: KNOWN("web.example.com", 22)}, "PUT");
check(unknown.status === 400 && (await unknown.json()).error?.includes("names no key for other.example.com"),
      "a known_hosts that doesn't name the server is refused");
const locked = await post("/api/ssh/other.example.com", {key: "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHI=\n-----END OPENSSH PRIVATE KEY-----",
                                                          knownHosts: KNOWN("other.example.com", 22)}, "PUT");
check(locked.status === 400, `a key with a passphrase is refused (${locked.status})`);

// Sessions get the servers they are for.
const session = async (body) => {
  const made = await (await post("/api/sessions", {agent: "bash", ...body})).json();
  await until(async () => !!(await get(api(`pods/${made.name}`))), 15);
  const run = await get(runs(made.name));
  const pod = await get(api(`pods/${made.name}`));
  return {made, run, pod, env: Object.fromEntries((pod?.spec.containers[0].env || []).map((e) => [e.name, e.value]))};
};
const inProject = await session({title: "In the project", project: "web"});
const ssh = (inProject.run?.spec.policy.credentials || []).filter((c) => c.kind === "sshKey");
check(ssh.length === 2, `a session of the project gets both servers (${ssh.length})`);
const web = ssh.find((c) => c.hosts?.[0] === "web.example.com");
check(web?.secretRef?.name === `${inProject.made.name}-ssh-web.example.com` && web.knownHostsSecretRef?.key === "known_hosts"
      && web.user === "deploy" && web.ports?.[0] === 2222, "as sshKey credentials naming its Secret, with user and port");
check(["everyone.example.com", "web.example.com"].every((h) => inProject.run.spec.policy.hosts.includes(h)), "and may reach them");
check(inProject.env.MULTIGR8_SSH_SERVERS === "deploy@everyone.example.com:22 deploy@web.example.com:2222",
      `it is told where it may log in (${inProject.env.MULTIGR8_SSH_SERVERS})`);
const perSession = await get(api(`secrets/${inProject.made.name}-ssh-web.example.com`));
const held = {...perSession?.data, ...perSession?.stringData};   // the fake keeps stringData as given
check(!!held["ssh-privatekey"] && !!held["known_hosts"], "its Secret holds the key and known_hosts, for gr8s");
check(!JSON.stringify(inProject.pod).includes("U0hTRUNSRVRLRVk") && !JSON.stringify(inProject.pod).includes("BEGIN OPENSSH"),
      "and the Pod never holds the key");

const outside = await session({title: "No project"});
const outsideSsh = (outside.run?.spec.policy.credentials || []).filter((c) => c.kind === "sshKey").map((c) => c.hosts[0]);
check(JSON.stringify(outsideSsh) === JSON.stringify(["everyone.example.com"]), `a session outside the project gets only the server for every session (${outsideSsh})`);
check(!outside.run.spec.policy.hosts.includes("web.example.com"), "and can't reach the other");

// Edit: the scope changes and the key is kept.
await evaluate(`window.confirm = () => true; [...document.querySelectorAll('[data-credential="ssh-web.example.com"] button')].find((b) => b.textContent === "Edit").click(); true`);
check(await evaluate(`$(".ssh-form [name=ssh-host]").value === "web.example.com" && $(".ssh-form [name=ssh-key]").value === ""`),
      "Edit fills the form, leaving the key out");
await evaluate(`(() => { const f = $(".ssh-form"); f.querySelector("[value=all]").checked = true;
  f.dispatchEvent(new Event("submit", {cancelable: true})); return true; })()`);
check(await until(async () => (await get(api("secrets/multigr8-credentials"))).metadata.annotations["multigr8.gr8s.io/ssh-web.example.com"].includes('"projects":null'), 5),
      "Save makes it for every session");
check((await get(api("secrets/multigr8-credentials"))).data["ssh-web.example.com"] === secret.data["ssh-web.example.com"], "keeping its key");

// Remove.
await evaluate(`[...document.querySelectorAll('[data-credential="ssh-web.example.com"] button')].find((b) => b.textContent === "Remove").click(); true`);
check(await until(async () => !(await secretHas("ssh-web.example.com")), 5), "Remove takes it out of the Secret");
check(!(await get(api("secrets/multigr8-credentials"))).metadata.annotations?.["multigr8.gr8s.io/ssh-web.example.com"], "with what went with it");

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// Projects (docs/prd.md, Phase 11; multigr8-kdw.1): the first session on a
// repository makes its project, which the GUI reconciles into a namespace of its
// own (baseline, a quota, a NetworkPolicy), a ServiceAccount and a RoleBinding
// to multigr8-project-agent; New project makes one without a repository; Archive
// stops its sessions and scales its workloads to zero; Delete lists what goes and
// takes the namespace with it.
//
//   node tests/projects.mjs
//
// A GUI on the fake API, in headless Chrome.
import {openChrome, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 0});
const call = async (method, path, body) => {
  const r = await fetch(it.base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await r.text();
  return {status: r.status, data: text ? JSON.parse(text) : null};
};
const projects = async () => (await call("GET", "/api/projects")).data;
const project = async (name) => (await projects()).find((p) => p.name === name);

// The first session on a repository makes its project.
const made = await call("POST", "/api/sessions", {agent: "bash", title: "First", repo: "https://github.com/atgreen/cl-tuition"});
check(made.status === 201, "a session on atgreen/cl-tuition");
check(await until(async () => (await project("atgreen-cl-tuition"))?.phase === "Active", 10), "makes project atgreen-cl-tuition, and it becomes Active");
const ns = "mg8-atgreen-cl-tuition";
const namespace = it.fake.other(`/api/v1/namespaces/${ns}`);
check(namespace?.metadata.labels["pod-security.kubernetes.io/enforce"] === "baseline", "its namespace is baseline, as VMs need");
check(it.fake.other(`/api/v1/namespaces/${ns}/serviceaccounts/agent`)?.automountServiceAccountToken === false, "it has a ServiceAccount, agent, whose token isn't mounted");
check(it.fake.other(`/apis/rbac.authorization.k8s.io/v1/namespaces/${ns}/rolebindings/agent`)?.roleRef.name === "multigr8-project-agent",
      "bound to multigr8-project-agent");
check(!!it.fake.other(`/api/v1/namespaces/${ns}/resourcequotas/agent`) && !!it.fake.other(`/apis/networking.k8s.io/v1/namespaces/${ns}/networkpolicies/project`),
      "with a quota and a NetworkPolicy");
const claim = await (await fetch(`${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/persistentvolumeclaims/${made.data.name}`)).json();
check(claim.metadata.annotations["multigr8.gr8s.io/project"] === "atgreen-cl-tuition", "the session records its project");
await call("POST", "/api/sessions", {agent: "bash", title: "Second", repo: "https://github.com/atgreen/cl-tuition.git"});
check((await projects()).length === 1, "a second session on it makes no other");

// New project, without a repository; a bad name is refused.
check((await call("POST", "/api/projects", {name: "notes", title: "Notes"})).status === 201, "New project without a repository");
check(await until(async () => !!it.fake.other("/api/v1/namespaces/mg8-notes"), 5), "gets its namespace");
check((await call("POST", "/api/projects", {name: "Bad Name"})).status === 400, "a bad name is refused");

// Archive stops its sessions.
check((await call("POST", "/api/projects/atgreen-cl-tuition/archive", {archived: true})).status === 200, "Archive");
check(await until(async () => (await project("atgreen-cl-tuition"))?.phase === "Archived", 10), "the project is Archived");
const states = async () => (await call("GET", "/api/sessions")).data.filter((s) => s.title === "First" || s.title === "Second").map((s) => s.state);
check(await until(async () => (await states()).every((s) => s === "stopped"), 15), `and its sessions stop (${await states()})`);
await call("POST", "/api/projects/atgreen-cl-tuition/archive", {archived: false});
check(await until(async () => (await project("atgreen-cl-tuition"))?.phase === "Active", 10), "unarchived, it is Active again");

// Delete lists what goes, then takes the namespace.
const contents = (await call("GET", "/api/projects/notes/contents")).data;
check(contents?.namespace === "mg8-notes", "Delete first lists what is in mg8-notes");
check((await call("DELETE", "/api/projects/notes")).status === 200, "Delete");
check(await until(async () => !(await project("notes")), 10), "the project goes");
check(!it.fake.other("/api/v1/namespaces/mg8-notes") && !it.fake.otherPaths().some((p) => p.includes("/namespaces/mg8-notes/")),
      "and its namespace with everything in it");

// The browser: projects in the palette.
const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("typeof app")) === "object", 30);
const labels = await evaluate(`(async () => { openPalette(); await new Promise((r) => setTimeout(r, 800));
  palette.items = paletteItems(); renderPalette(); const l = palette.shown.map((x) => x.label); $("#palette").close(); return l; })()`);
check(labels.includes("New project…"), "the palette offers New project…");
// The sidebar lists projects, one without sessions too.
await fetch(`${it.base}/api/projects`, {method: "POST", headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({name: "empty-one", title: "Empty one"})});
check(await until(async () => (await evaluate(`[...document.querySelectorAll('[data-kind="project"]')].map((e) => e.textContent).join("|")`)).includes("Empty one0"), 10),
      "the sidebar lists a project with no sessions yet, by its title");
check((await evaluate(`[...document.querySelectorAll('[data-kind="project"]')].some((e) => e.dataset.key === "atgreen-cl-tuition" && e.textContent.endsWith("2"))`)),
      "and counts a project's sessions");
check(labels.includes("Archive project atgreen-cl-tuition"), "and Archive for each project");

// New session: a session works in the project chosen, with no repository too.
await evaluate(`select({kind: "project", key: "empty-one"}); true`);
await evaluate(`openNewDialog(); true`);
check(await evaluate(`$("#project-select").value`) === "empty-one", "New session preselects the project in view");
check(await evaluate(`[...$("#project-select").options].some((o) => o.textContent === "Empty one (empty-one)")`),
      "and lists projects by title");
await evaluate(`$("#agent-select").value = "bash"; $("#new-form").requestSubmit($("#create-button")); true`);
check(await until(async () => [...(await (await fetch(`${it.base}/api/sessions`)).json())]
                    .some((s) => s.projectName === "empty-one"), 15),
      "the session made is in that project");
check(await until(async () => (await evaluate(`[...document.querySelectorAll('[data-kind="project"]')].map((e) => e.textContent).join("|")`)).includes("Empty one1"), 10),
      "and counted there");
const refused = await fetch(`${it.base}/api/sessions`, {method: "POST", headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({agent: "bash", repo: "", title: "x", project: "no-such"})});
check(refused.status === 400, `a project that isn't there is refused (${refused.status})`);

// Another install on the cluster holds mg8-theirs: this one leaves it be (multigr8-ejs).
const theirs = {apiVersion: "v1", kind: "Namespace", metadata: {name: "mg8-theirs",
  labels: {"multigr8.gr8s.io/install": "son-agents"}, annotations: {"gr8.gr8s.io/gr8runs-from": "son-agents"}}};
it.fake.setOther("/api/v1/namespaces/mg8-theirs", theirs);
check((await call("POST", "/api/projects", {name: "theirs"})).status === 201, "a project whose namespace another install holds");
check(await until(async () => (await project("theirs"))?.phase === "Conflict", 10), `is in Conflict (${(await project("theirs"))?.phase})`);
check(/another install/.test((await project("theirs"))?.problem || ""), "saying why");
check(it.fake.other("/api/v1/namespaces/mg8-theirs").metadata.annotations["gr8.gr8s.io/gr8runs-from"] === "son-agents" &&
      !it.fake.other("/api/v1/namespaces/mg8-theirs/serviceaccounts/agent"), "and nothing of the other install's is changed");
check(await until(async () => await evaluate(`!!document.querySelector('[data-kind="project"][data-key="theirs"] .phase-conflict')`), 5),
      "the sidebar marks it");
await call("DELETE", "/api/projects/theirs");
check(await until(async () => !(await project("theirs")), 10), "deleting it");
check(!!it.fake.other("/api/v1/namespaces/mg8-theirs"), "leaves the other install's namespace");

it.stop();

// At scale: a hundred sessions over 17 repositories make 17 projects, once, and the GUI
// doesn't keep writing to them.
const big = await startGuiOnFake({sessions: 100, running: 100, repos: 17});
const bigProjects = async () => (await (await fetch(`${big.base}/api/projects`)).json());
check(await until(async () => (await bigProjects()).length === 17 && (await bigProjects()).every((p) => p.phase === "Active"), 60),
      "100 sessions over 17 repositories make 17 projects");
const writes = () => Object.entries(big.fake.stats()).filter(([k]) => /^(PATCH|POST|patch projects|create projects)/.test(k))
  .reduce((n, [, v]) => n + v, 0);
const settled = writes();
await new Promise((r) => setTimeout(r, 25000));
check(writes() === settled, `and, settled, write nothing more through a housekeeping pass (${settled} then ${writes()})`);
big.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

// Placement (multigr8-j31.2): a project a cluster lists has its namespace and its
// sessions on that cluster; a fork starts beside its parent; any other session
// starts on the GUI's own cluster.
//
//   node tests/placement.mjs
//
// A GUI on the fake API, and a second fake API as the cloud cluster.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {startFakeKube} from "./fake-kube.mjs";
import {startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const cloud = await startFakeKube({sessions: 0, namespace: "cloud", prefix: "s-cloud-"});
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "multigr8-placement-"));
fs.writeFileSync(path.join(dir, "cloud.kubeconfig"), JSON.stringify({
  apiVersion: "v1", kind: "Config", "current-context": "cloud",
  clusters: [{name: "cloud", cluster: {server: cloud.url}}],
  users: [{name: "cloud", user: {token: "cloud"}}],
  contexts: [{name: "cloud", context: {cluster: "cloud", user: "cloud", namespace: "cloud"}}],
}));
fs.writeFileSync(path.join(dir, "clusters.json"), JSON.stringify([
  {name: "cloud", kubeconfig: path.join(dir, "cloud.kubeconfig"), namespace: "cloud", projects: ["placed"]},
]));

const it = await startGuiOnFake({sessions: 0, env: {MULTIGR8_CLUSTERS: path.join(dir, "clusters.json")}});
const call = async (method, url, body) => {
  const r = await fetch(it.base + url, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await r.text();
  return {status: r.status, data: text ? JSON.parse(text) : null};
};
const sessions = async () => (await call("GET", "/api/sessions")).data;

// The project's namespace is made where its sessions will run.
check((await call("POST", "/api/projects", {name: "placed", title: "Placed"})).status === 201, "a project the cloud lists");
check(await until(() => !!cloud.other("/api/v1/namespaces/mg8-placed"), 15), "its namespace is made on the cloud");
check(!it.fake.other("/api/v1/namespaces/mg8-placed"), "not at home");
check(!!it.fake.get("projects", "placed"), "the Project itself stays at home");

// Its sessions start there; others at home.
const up = await call("POST", "/api/sessions", {agent: "bash", title: "Up there", project: "placed"});
const down = await call("POST", "/api/sessions", {agent: "bash", title: "Down here"});
check(up.status === 201 && down.status === 201, `both made (${up.status}, ${down.status})`);
const upName = up.data?.name, downName = down.data?.name;
check(!!cloud.get("persistentvolumeclaims", upName) && !it.fake.get("persistentvolumeclaims", upName),
      "the project's session is claimed on the cloud");
check(await until(() => !!cloud.get("pods", upName), 15), "and runs there");
check(!!it.fake.get("persistentvolumeclaims", downName) && !cloud.get("persistentvolumeclaims", downName),
      "the other is claimed at home");
check(await until(async () => (await sessions()).find((s) => s.name === upName)?.cluster === "cloud", 10),
      "listed on cloud");

// A fork is made beside its parent.
const fork = await call("POST", `/api/sessions/${upName}/fork`);
check(fork.status === 201 || fork.status === 200, `a fork of it (${fork.status})`);
const forkName = fork.data?.name;
check(!!forkName && await until(() => !!cloud.get("persistentvolumeclaims", forkName), 15), "is claimed on the cloud too");

it.stop();
cloud.close();
fs.rmSync(dir, {recursive: true, force: true});
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

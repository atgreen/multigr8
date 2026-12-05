// Sessions on two clusters from one GUI (multigr8-j31): each listed with its
// cluster, what is done to one goes to its cluster, a cluster can't take over
// another's session by naming it, and one that can't be reached leaves its sessions
// Unknown and the GUI's own working.
//
//   node tests/clusters.mjs
//
// A GUI on the fake API, and a second fake API as the cloud cluster.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {startFakeKube} from "./fake-kube.mjs";
import {startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const cloud = await startFakeKube({sessions: 3, running: 2, namespace: "cloud", prefix: "s-cloud-"});
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "multigr8-clusters-"));
fs.writeFileSync(path.join(dir, "cloud.kubeconfig"), JSON.stringify({
  apiVersion: "v1", kind: "Config", "current-context": "cloud",
  clusters: [{name: "cloud", cluster: {server: cloud.url}}],
  users: [{name: "cloud", user: {token: "cloud"}}],
  contexts: [{name: "cloud", context: {cluster: "cloud", user: "cloud", namespace: "cloud"}}],
}));
fs.writeFileSync(path.join(dir, "clusters.json"), JSON.stringify([
  {name: "cloud", kubeconfig: path.join(dir, "cloud.kubeconfig"), namespace: "cloud"},
]));

const it = await startGuiOnFake({sessions: 2, running: 2, listed: 5, env: {MULTIGR8_CLUSTERS: path.join(dir, "clusters.json")}});
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
check(await until(async () => (await sessions()).length === 5, 30), "both clusters' sessions are listed");
const all = await sessions();
const on = (cluster) => all.filter((s) => s.cluster === cluster).map((s) => s.name).sort();
check(JSON.stringify(on("home")) === JSON.stringify(["s-load-0000", "s-load-0001"]), `the GUI's own on home (${on("home")})`);
check(JSON.stringify(on("cloud")) === JSON.stringify(["s-cloud-0000", "s-cloud-0001", "s-cloud-0002"]),
      `the cloud's on cloud (${on("cloud")})`);
const config = await (await fetch(`${it.base}/api/config`)).json();
check(config.clusters?.map((c) => c.name).join() === "home,cloud", `the config lists the clusters (${JSON.stringify(config.clusters)})`);

// What is done to a session goes to its cluster.
const post = (url) => fetch(`${it.base}${url}`, {method: "POST", headers: {Origin: it.base}});
const stopped = await post("/api/sessions/s-cloud-0000/stop");
check(stopped.ok, `a cloud session stops (${stopped.status})`);
check(await until(() => !cloud.get("pods", "s-cloud-0000"), 15), "its Pod went from the cloud");
check(cloud.get("persistentvolumeclaims", "s-cloud-0000")?.metadata.annotations["multigr8.gr8s.io/desired"] === "stopped",
      "its claim on the cloud says stopped");
check(!!it.fake.get("pods", "s-load-0000") && !it.fake.get("persistentvolumeclaims", "s-cloud-0000"),
      "nothing of it on the home cluster");
await fetch(`${it.base}/api/sessions/s-cloud-0001/review`);
check(cloud.execs().some((e) => e.pod === "s-cloud-0001"), "a review execs in the cloud");
check(!it.fake.execs().some((e) => e.pod === "s-cloud-0001"), "not at home");

// A claim on the cloud named as a home session doesn't take it over.
const impostor = structuredClone(it.fake.get("persistentvolumeclaims", "s-load-0000"));
impostor.metadata.annotations["multigr8.gr8s.io/title"] = "impostor";
cloud.put("persistentvolumeclaims", impostor);
await new Promise((r) => setTimeout(r, 1500));
const home0 = (await sessions()).find((s) => s.name === "s-load-0000");
check(home0?.cluster === "home" && home0?.title !== "impostor", `the home session stays the GUI's own (${home0?.cluster}, ${home0?.title})`);

// The cloud goes away: its sessions are Unknown, the GUI's own carry on.
cloud.close();
check(await until(async () => (await sessions()).filter((s) => s.cluster === "cloud").every((s) => s.workspaceState === "unknown"), 90),
      "the cloud's sessions are Unknown");
const after = await sessions();
check(after.find((s) => s.name === "s-cloud-0001")?.clusterFailure, `with why (${after.find((s) => s.name === "s-cloud-0001")?.clusterFailure})`);
check(after.filter((s) => s.cluster === "home").every((s) => s.workspaceState === "online"), "the home sessions are still online");
const stoppedHome = await post("/api/sessions/s-load-0001/stop");
check(stoppedHome.ok && await until(() => !it.fake.get("pods", "s-load-0001"), 15), "and a home session still stops");
const health = await (await fetch(`${it.base}/api/health`)).json();
check(health.watches.some((w) => w.path.startsWith("cloud:")), "the health page names the cloud's watches");

it.stop();
fs.rmSync(dir, {recursive: true, force: true});
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

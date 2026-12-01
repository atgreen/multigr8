// End-to-end test of fencing on a cluster you administer, run by
// scripts/verify-fencing.sh: a GUI from source with MULTIGR8_EGRESS=gr8s on
// multigr8-agents, after the install manifests.
//
// It checks a session reaches its hosts and nothing else, that a refused host
// becomes an approval which Allow turns into a reachable host, that git's
// token is a stand-in, that flows are recorded, that the admission policy
// refuses a policy the GUI should not write, and that an AgentSession runs.
import {execFileSync} from "node:child_process";

const base = process.argv[2] || "http://127.0.0.1:8090";
const origin = new URL(base).origin;
const ns = "multigr8-agents";
let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const kubectl = (...args) => {
  try { return {ok: true, out: execFileSync("kubectl", args, {encoding: "utf8", stdio: ["ignore", "pipe", "pipe"]})}; }
  catch (e) { return {ok: false, out: `${e.stdout || ""}${e.stderr || ""}`}; }
};
const inPod = (name, script) => kubectl("-n", ns, "exec", name, "-c", "agent", "--", "sh", "-c", script);

async function call(method, path, body) {
  const response = await fetch(base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: origin, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await response.text();
  return {status: response.status, data: text ? JSON.parse(text) : null};
}
const session = async (name) => (await call("GET", "/api/sessions")).data.find((s) => s.name === name);
async function until(predicate, seconds = 60) {
  for (let i = 0; i < seconds; i++) { if (await predicate()) return true; await sleep(1000); }
  return false;
}
// curl through the session's own trust bundle, as its tools do.
const curl = (name, url) => inPod(name,
  `. /home/agent/.multigr8/toolkit/bin/multigr8-trust; curl -sS -m 20 -o /dev/null -w '%{http_code}' ${url}`);

const created = await call("POST", "/api/sessions", {agent: "bash", title: "Fenced",
  repo: "https://github.com/atgreen/gr8", branch: "multigr8/fenced", hosts: ["example.com"]});
check(created.status === 201, `create a fenced session (${JSON.stringify(created.data)})`);
const name = created.data.name;
check(await until(async () => (await session(name))?.phase === "Running", 240), "it runs (the clone reached github.com)");

// Its policy.
const policy = kubectl("get", "clusternetworkpolicies.policy.networking.k8s.io", `multigr8-${name}`, "-o", "json");
check(policy.ok, "its ClusterNetworkPolicy exists");
if (policy.ok) {
  const p = JSON.parse(policy.out);
  check(p.spec.tier === "Admin" && p.spec.priority >= 20, "Admin tier, priority 20 or above");
  check(JSON.stringify(p.spec.egress).includes("example.com"), "it accepts the session's extra host");
}

// Default deny.
check(curl(name, "https://example.com/").out.endsWith("200"), "an allowed host answers");
const refused = curl(name, "https://example.org/");
check(!refused.out.endsWith("200"), `an unlisted host does not (${refused.out.trim().slice(-60)})`);
check(!inPod(name, "curl -sS -m 10 -o /dev/null https://kubernetes.default.svc").ok, "the API server is out of reach");

// Approvals: the node holds a connection to an unlisted host; the GUI shows it.
const held = inPod(name, ". /home/agent/.multigr8/toolkit/bin/multigr8-trust; (curl -sS -m 70 -o /dev/null https://example.net/ &) ; echo started");
check(held.ok, "ask for an unlisted host");
check(await until(async () => (await session(name))?.approvals?.some((a) => a.host === "example.net"), 60),
      "it shows as an approval, and the session needs you");
check((await call("POST", `/api/sessions/${name}/approvals`, {host: "example.net", allow: true})).status === 200, "Allow");
check(await until(async () => curl(name, "https://example.net/").out.endsWith("200"), 30), "the host answers after Allow");
check((await session(name)).approved.includes("example.net"), "the approval is recorded on the session");

// Refuse labels the Pod as gr8 does.
inPod(name, "(curl -sS -m 70 -o /dev/null https://example.edu/ &) ; true");
if (await until(async () => (await session(name))?.approvals?.some((a) => a.host === "example.edu"), 60)) {
  await call("POST", `/api/sessions/${name}/approvals`, {host: "example.edu", allow: false});
  const labels = JSON.parse(kubectl("-n", ns, "get", "pod", name, "-o", "json").out).metadata.labels;
  check(Object.keys(labels).some((k) => k.startsWith("gr8s.io/refuse-")), "Refuse labels the Pod");
} else check(false, "a second approval appears");

// Credentials: the Pod holds a stand-in, the Secret holds the real token.
const env = inPod(name, "printf %s \"$GIT_TOKEN\"").out;
check(/^gr8_[0-9a-f]{32}$/.test(env), `GIT_TOKEN is a stand-in (${env.slice(0, 8)}…)`);
const secret = kubectl("-n", ns, "get", "secret", `${name}-git-github.com`, "-o", "jsonpath={.metadata.annotations.gr8s\\.io/stand-in}");
check(secret.ok && secret.out === env, "its Secret records the same stand-in");
check(kubectl("-n", ns, "get", "securityprofiles.agents.kruise.io", `multigr8-${name}`).ok, "its SecurityProfile exists");

// Flows.
check(await until(async () => (await call("GET", `/api/sessions/${name}/history`)).data.length > 0, 60),
      "the session's network history fills");

// The admission policy holds the GUI to its own sessions' policies.
const forged = {apiVersion: "policy.networking.k8s.io/v1alpha2", kind: "ClusterNetworkPolicy",
  metadata: {name: "multigr8-s-forged"},
  spec: {tier: "Admin", priority: 20,
    subject: {pods: {namespaceSelector: {matchLabels: {"kubernetes.io/metadata.name": ns}},
                     podSelector: {matchLabels: {"multigr8.gr8s.io/session": "s-forged"}}}},
    egress: [{name: "all", action: "Accept", to: [{networks: ["0.0.0.0/0"]}]}]}};
const vap = execFileSyncSafe(["create", "--as=system:serviceaccount:multigr8:multigr8", "-f", "-"], JSON.stringify(forged));
check(!vap.ok && /hostnames/.test(vap.out), `a policy accepting addresses is refused for the GUI (${vap.out.trim().split("\n")[0]})`);
const other = {...forged, metadata: {name: "not-multigr8"}};
const vap2 = execFileSyncSafe(["create", "--as=system:serviceaccount:multigr8:multigr8", "-f", "-"], JSON.stringify(other));
check(!vap2.ok, "a policy not named for a session is refused for the GUI");

function execFileSyncSafe(args, input) {
  try { return {ok: true, out: execFileSync("kubectl", args, {input, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"]})}; }
  catch (e) { return {ok: false, out: `${e.stdout || ""}${e.stderr || ""}`}; }
}

// Stop removes the policy and credentials with the Pod.
await call("POST", `/api/sessions/${name}/stop`);
check(await until(() => !kubectl("get", "clusternetworkpolicies.policy.networking.k8s.io", `multigr8-${name}`).ok, 60),
      "stop removes the session's policy");
check(!kubectl("-n", ns, "get", "secret", `${name}-git-github.com`).ok, "and its credential Secret");
await call("DELETE", `/api/sessions/${name}`);

// AgentSession.
const object = {apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "AgentSession",
  metadata: {name: "verify-fencing", namespace: ns}, spec: {agent: "bash", title: "From kubectl"}};
check(execFileSyncSafe(["apply", "-f", "-"], JSON.stringify(object)).ok, "apply an AgentSession");
check(await until(async () => (await session("s-verify-fencing"))?.phase === "Running", 180), "its session runs");
check(await until(() => kubectl("-n", ns, "get", "agentsession", "verify-fencing", "-o", "jsonpath={.status.state}").out.length > 0, 60),
      "its status reports the session");
kubectl("-n", ns, "delete", "agentsession", "verify-fencing");
check(await until(async () => !(await session("s-verify-fencing")), 120), "deleting it deletes the session");

console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

// End-to-end test of fencing on a cluster you administer, run by
// scripts/verify-fencing.sh: a GUI from source with MULTIGR8_EGRESS=gr8s on
// multigr8-agents, after the install manifests.
//
// It checks a session reaches its hosts and nothing else, that a refused host
// becomes an approval which Allow turns into a reachable host, that git's
// token is a stand-in gr8s minted, that flows are recorded, that the GUI declares
// a Gr8Run and may write no policy itself (docs/prd.md, Phase 7), and that an
// AgentSession runs. Needs a gr8s that knows Gr8Run.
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
function execFileSyncSafe(args, input) {
  try { return {ok: true, out: execFileSync("kubectl", args, {input, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"]})}; }
  catch (e) { return {ok: false, out: `${e.stdout || ""}${e.stderr || ""}`}; }
}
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
  repo: "https://github.com/atgreen/gr8", branch: "multigr8/fenced", hosts: ["example.com"],
  ...(process.env.E2E_SIZE ? {size: process.env.E2E_SIZE} : {})});
check(created.status === 201, `create a fenced session (${JSON.stringify(created.data)})`);
const name = created.data.name;
check(await until(async () => (await session(name))?.phase === "Running", 240), "it runs (the clone reached github.com)");

// Its run, declared to gr8s, and what gr8s built from it.
const run = kubectl("-n", ns, "get", "gr8runs.gr8.gr8s.io", name, "-o", "json");
check(run.ok, "its Gr8Run exists");
const gr8run = run.ok ? JSON.parse(run.out) : null;
if (gr8run) {
  check(gr8run.spec.policy.hosts.includes("example.com"), "it lists the session's extra host");
  check(!(gr8run.status?.refused?.length), `gr8s refused none of it (${JSON.stringify(gr8run.status?.refused || [])})`);
}
const built = `gr8run.${ns}.${name}`;
check(kubectl("get", "clusternetworkpolicies.policy.networking.k8s.io", built).ok, "gr8s built its ClusterNetworkPolicy");

// Under gr8 (docs/prd.md, Phase 7), when the GUI mounts it: gr8 is the agent's first
// process, Landlock confines the agent's shell, and the agent is told its sandbox.
// A kubectl exec is beside gr8, not under it, so these run in the agent's tmux.
if (process.env.MULTIGR8_GR8_IMAGE) {
  const pid1 = inPod(name, "tr '\\0' ' ' </proc/1/cmdline").out;
  check(pid1.startsWith("/opt/gr8/gr8 --in-pod"), `gr8 is PID 1 (${pid1.trim().slice(0, 60)})`);
  const tmux = "/home/agent/.multigr8/toolkit/bin/tmux -S /tmp/multigr8.tmux";
  inPod(name, `${tmux} send-keys -t main '(echo x > /dev/termination-log) 2>/dev/null && echo written > ~/gr8-check || echo denied > ~/gr8-check; echo context=\${#GR8_AGENT_CONTEXT} >> ~/gr8-check' Enter`);
  check(await until(() => inPod(name, "cat ~/gr8-check").out.includes("context="), 20), "the agent's shell ran the check");
  const seen = inPod(name, "cat ~/gr8-check").out;
  check(seen.includes("denied"), "Landlock denies the agent a write outside its workspace");
  check(inPod(name, "(echo x > /dev/termination-log) && echo written").out.includes("written"),
        "which a process beside gr8 may make, so the denial is gr8's");
  check(/context=[1-9]/.test(seen), "the agent is told it runs in gr8's sandbox");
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

// Credentials: the Pod holds the stand-in gr8s minted, never the token.
const env = inPod(name, "printf %s \"$GIT_TOKEN\"").out;
check(/^gr8_[0-9a-f]{32}$/.test(env), `GIT_TOKEN is a stand-in (${env.slice(0, 8)}…)`);
const published = JSON.parse(kubectl("-n", ns, "get", "gr8runs.gr8.gr8s.io", name, "-o", "json").out).status?.credentials || [];
check(published.some((c) => c.env === "GIT_TOKEN" && c.standIn === env), "the one gr8s published on the Gr8Run");
check(kubectl("-n", ns, "get", "securityprofiles.agents.kruise.io", `gr8run-${name}`).ok, "gr8s built its SecurityProfile");

// Flows.
check(await until(async () => (await call("GET", `/api/sessions/${name}/history`)).data.length > 0, 60),
      "the session's network history fills");

// One compiler: the GUI may write no policy of its own.
const canI = kubectl("auth", "can-i", "create", "clusternetworkpolicies.policy.networking.k8s.io",
                     "--as=system:serviceaccount:multigr8:multigr8");
check(!canI.ok || canI.out.trim() === "no", "the GUI can't write a ClusterNetworkPolicy");

// Stop removes the policy and credentials with the Pod.
await call("POST", `/api/sessions/${name}/stop`);
check(await until(() => !kubectl("-n", ns, "get", "gr8runs.gr8.gr8s.io", name).ok, 60), "stop removes the session's Gr8Run");
check(await until(() => !kubectl("get", "clusternetworkpolicies.policy.networking.k8s.io", built).ok, 60),
      "and gr8s the policy it built");
check(!kubectl("-n", ns, "get", "secret", `${name}-git-github.com`).ok, "and its credential Secret");
await call("DELETE", `/api/sessions/${name}`);

// AgentSession.
const object = {apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "AgentSession",
  metadata: {name: "verify-fencing", namespace: ns}, spec: {agent: "bash", title: "From kubectl",
                                                            ...(process.env.E2E_SIZE ? {size: process.env.E2E_SIZE} : {})}};
check(execFileSyncSafe(["apply", "-f", "-"], JSON.stringify(object)).ok, "apply an AgentSession");
check(await until(async () => (await session("s-verify-fencing"))?.phase === "Running", 180), "its session runs");
check(await until(() => kubectl("-n", ns, "get", "agentsession", "verify-fencing", "-o", "jsonpath={.status.state}").out.length > 0, 60),
      "its status reports the session");
kubectl("-n", ns, "delete", "agentsession", "verify-fencing");
check(await until(async () => !(await session("s-verify-fencing")), 120), "deleting it deletes the session");

console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

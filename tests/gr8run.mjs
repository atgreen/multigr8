// Sessions under gr8 (docs/prd.md, Phase 7; multigr8-1uy.7): with gr8s egress the
// GUI declares each session's run as a Gr8Run and builds no policy objects; the
// Pod holds only the stand-ins gr8s published, runs gr8 --in-pod from an image
// volume, and carries gr8's sandbox labels. Allow widens the Gr8Run; stop takes it.
//
//   node tests/gr8run.mjs
//
// A GUI on the fake API, which stands in for gr8s's Gr8Run controller.
import {startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const GR8 = "registry.example/gr8@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const it = await startGuiOnFake({sessions: 0, env: {MULTIGR8_EGRESS: "gr8s", MULTIGR8_GR8_IMAGE: GR8,
                                                    MULTIGR8_CREDENTIALS: "multigr8-credentials"}});
// With API keys left over from before: subscriptions only (multigr8-qkz), so ignored.
it.fake.secret("multigr8-credentials", {"claude-oauth-token": "sk-ant-oat01-REAL", "git-github.com": "ghp_REAL",
                                        "anthropic-api-key": "sk-ant-api03-REAL"});
const api = (path) => `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/${path}`;
const runs = (name = "") => `${it.fake.url}/apis/gr8.gr8s.io/v1alpha1/namespaces/${it.fake.namespace}/gr8runs${name && "/" + name}`;
const get = async (url) => { const r = await fetch(url); return r.ok ? r.json() : null; };
const call = async (method, path, body) => {
  const r = await fetch(it.base + path, {method, body: body && JSON.stringify(body),
    headers: {Origin: it.base, ...(body ? {"Content-Type": "application/json"} : {})}});
  const text = await r.text();
  return {status: r.status, data: text ? JSON.parse(text) : null};
};

const created = await call("POST", "/api/sessions", {agent: "claude", title: "Under gr8",
  repo: "https://github.com/atgreen/gr8", branch: "multigr8/gr8", hosts: ["example.com"]});
check(created.status === 201, `create a session (${JSON.stringify(created.data).slice(0, 120)})`);
const name = created.data?.name;
check(await until(async () => !!(await get(api(`pods/${name}`))), 20), "its Pod is made");

const run = await get(runs(name));
check(!!run, "a Gr8Run declares its run");
check(run?.spec.pod === name && run?.spec.command === "claude", "for its Pod and agent");
check(["api.anthropic.com", "github.com", "example.com"].every((h) => run?.spec.policy.hosts.includes(h)),
      `with its hosts (${run?.spec.policy.hosts.join(" ")})`);
const refs = (run?.spec.policy.credentials || []).map((c) => c.secretRef.name).sort();
const start = refs[0]?.split("-").at(-1);
check(/^[a-z0-9]{6}$/.test(start || "") &&
      JSON.stringify(refs) === JSON.stringify([`${name}-claude-oauth-token-${start}`, `${name}-git-github.com-${start}`]),
      `and its credentials by this start's Secrets (${refs.join(" ")})`);
check(!JSON.stringify(run).includes("REAL"), "the Gr8Run holds no token");
// Its project's namespace, as the project's ServiceAccount (multigr8-kdw.2).
check(run?.spec.cluster?.namespace === "mg8-atgreen-gr8" && run.spec.cluster.serviceAccount === "agent",
      `it acts in its project's namespace as agent (${JSON.stringify(run?.spec.cluster)})`);
check(await until(() => it.fake.other("/api/v1/namespaces/mg8-atgreen-gr8")?.metadata.annotations?.["gr8.gr8s.io/gr8runs-from"] === it.fake.namespace, 10),
      "which grants Gr8Runs from the sessions' namespace");
check(it.warnings.some((w) => w.includes("anthropic-api-key") && w.includes("subscriptions only")),
      "an API key gets no stand-in, and the log says why");
check(!Object.keys(it.fake.stats()).some((k) => /clusternetworkpolicies|securityprofiles/.test(k)),
      "the GUI writes no ClusterNetworkPolicy or SecurityProfile");

const pod = await get(api(`pods/${name}`));
const agent = pod.spec.containers.find((c) => c.name === "agent");
const env = Object.fromEntries(agent.env.map((e) => [e.name, e.value]));
const published = Object.fromEntries(run.status.credentials.map((c) => [c.env, c.standIn]));
check(env.CLAUDE_CODE_OAUTH_TOKEN === published.CLAUDE_CODE_OAUTH_TOKEN && env.CLAUDE_CODE_OAUTH_TOKEN.startsWith("gr8_"),
      "the Pod holds the Claude stand-in gr8s published");
check(env.GIT_TOKEN === published.GIT_TOKEN && env.GH_TOKEN === env.GIT_TOKEN, "and git's, for gh too");
check(!JSON.stringify(pod).includes("REAL"), "and no real token");
check(!("ANTHROPIC_API_KEY" in env), "and no API key's variable");
check(env.MULTIGR8_KUBE_NAMESPACE === "mg8-atgreen-gr8" && env.KUBECONFIG === "/home/agent/.kube/config",
      "the session is told its namespace, and kubectl where its config is");
check(pod.spec.automountServiceAccountToken === false, "and holds no ServiceAccount token");
check(agent.command.slice(0, 5).join(" ") === "/opt/gr8/gr8 --in-pod --cwd /home/agent --" &&
      agent.command.at(-1) === "claude", `its agent runs under gr8 (${agent.command.join(" ")})`);
// Pod Security restricted allows no image volume, so an init container copies gr8 (multigr8-1uy.14).
const copier = pod.spec.initContainers.find((c) => c.name === "gr8");
check(copier?.image === GR8 && copier.command.join(" ") === "/gr8 --install /opt/gr8" &&
      pod.spec.volumes.find((v) => v.name === "gr8")?.emptyDir &&
      agent.volumeMounts.find((m) => m.name === "gr8")?.readOnly === true, "gr8 is copied into an emptyDir the agent runs it from");
check(pod.metadata.labels["gr8s.io/gr8-command"] === "claude" && pod.metadata.labels["gr8s.io/gr8-run"] === name,
      "the Pod carries gr8's sandbox labels");
check(pod.spec.readinessGates?.[0]?.conditionType === "gr8s.io/NetworkReady", "and waits on its network as gr8's do");

check((await call("POST", `/api/sessions/${name}/approvals`, {host: "pypi.org", allow: true})).status === 200, "Allow a host");
check(await until(async () => (await get(runs(name)))?.spec.policy.hosts.includes("pypi.org"), 5), "the Gr8Run gains it");
check((await get(runs(name))).spec.policy.credentials.length === 2, "and keeps its credentials");

await call("POST", `/api/sessions/${name}/stop`);
check(await until(async () => !(await get(runs(name))), 20), "stop takes the Gr8Run");
const secrets = (await get(api("secrets"))).items.map((s) => s.metadata.name);
check(!secrets.some((s) => s.startsWith(name)), "and the session's credential Secrets");
check(secrets.includes("multigr8-credentials"), "but not the real tokens' own Secret");

// Started again, the run is declared again before the Pod.
await call("POST", `/api/sessions/${name}/start`);
check(await until(async () => !!(await get(api(`pods/${name}`))) && !!(await get(runs(name))), 20), "start declares it again");
// Each start writes Secrets of its own, then removes the others, so the Gr8Run never
// names one that is gone (multigr8-d6q).
const ownSecrets = async () => (await get(api("secrets"))).items.map((s) => s.metadata.name).filter((s) => s.startsWith(name)).sort();
const named = async () => (await get(runs(name))).spec.policy.credentials.map((c) => c.secretRef.name).sort();
const first = await named();
check(JSON.stringify(await ownSecrets()) === JSON.stringify(first), `its Secrets are those its Gr8Run names (${first.join(" ")})`);
check((await call("POST", `/api/sessions/${name}/stop`)).status < 300 &&
      await until(async () => !(await get(api(`pods/${name}`))), 20), "stop it once more");
// As a restart that kept its Gr8Run: earlier Secrets are still there when it starts.
it.fake.putUnseen("secrets", {apiVersion: "v1", kind: "Secret", data: {},
  metadata: {name: `${name}-git-github.com-old111`, namespace: it.fake.namespace,
             labels: {"app.kubernetes.io/managed-by": "multigr8", "multigr8.gr8s.io/session": name}}});
await call("POST", `/api/sessions/${name}/start`);
check(await until(async () => !!(await get(api(`pods/${name}`))), 20), "and start it again");
const second = await named();
check(second.every((s, i) => s !== first[i]), `the new start names new Secrets (${second.join(" ")})`);
check(JSON.stringify(await ownSecrets()) === JSON.stringify(second), `and only those are left (${(await ownSecrets()).join(" ")})`);

// A Gr8Run gr8s refuses fails the start at once, saying why, as JSON the page can show.
it.fake.refuseGr8Runs("credentials[0]: no room for it");
const began = Date.now();
const refusedStart = await fetch(it.base + "/api/sessions", {method: "POST", body: JSON.stringify({agent: "claude", repo: ""}),
  headers: {Origin: it.base, "Content-Type": "application/json"}});
const text = await refusedStart.text();
let said = null;
try { said = JSON.parse(text).error; } catch {}
check(refusedStart.status === 500 && /refused .*no room for it/.test(said || ""), `a refused Gr8Run is said as JSON (${refusedStart.status} ${text.slice(0, 120)})`);
check(Date.now() - began < 10000, `without waiting for stand-ins that won't come (${Date.now() - began} ms)`);
it.fake.refuseGr8Runs(null);

it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

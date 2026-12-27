// A fake Kubernetes API for load tests: the calls the GUI makes, served from
// memory, for many sessions at once. No cluster, no Pods.
//
//   node tests/fake-kube.mjs [--sessions N] [--running R] [--port P]
//
// It holds N session claims, R of them running with a Running Pod, and serves
// list and watch for Pods and claims, GET, POST, PATCH and DELETE of each, and
// 404 for anything else (so the AgentSession controller turns itself off, and
// exec fails as it would on a lost Pod). GET /fake/stats counts requests by
// kind, so a test can check what the GUI asks for at steady state.
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";

export const SELECTOR_LABEL = "app.kubernetes.io/managed-by";

// What deploy/crd.yaml's Mission schema declares of spec: a real API server drops
// (or, strictly, refuses) other fields and refuses other strategies, so the fake
// does too (multigr8-00x), and a field the GUI writes but the CRD lacks shows here.
const missionSchema = (() => {
  const crd = fs.readFileSync(new URL("../deploy/crd.yaml", import.meta.url), "utf8");
  const mission = crd.slice(crd.indexOf("kind: Mission"));
  const spec = mission.slice(mission.indexOf("            spec:"), mission.indexOf("            status:"));
  return {fields: new Set([...spec.matchAll(/^ {16}([A-Za-z]+):/gm)].map((m) => m[1])),
          strategies: /enum: \[([^\]]*)\]/.exec(spec)[1].split(",").map((s) => s.trim())};
})();
export const missionSpecFields = missionSchema.fields;
const NOTE = "multigr8.gr8s.io/";

export function startFakeKube({sessions = 100, running = sessions, port = 0, namespace = "fake", missions = 0, nodes = null, repos = 17,
                               missionsInstalled = true, codex = [], prefix = "s-load-"} = {}) {
  let version = 1;
  // Whether the Mission resource is installed: a test can install it later.
  let missionsRoute = missionsInstalled;
  const flowWatchers = new Set();
  const store = {pods: new Map(), persistentvolumeclaims: new Map(), missions: new Map(), configmaps: new Map(), events: new Map(),
                 secrets: new Map(), gr8runs: new Map(), projects: new Map()};
  const watchers = {pods: new Set(), persistentvolumeclaims: new Set(), missions: new Set(), configmaps: new Set(), events: new Set(),
                    secrets: new Set(), gr8runs: new Set(), projects: new Set()};
  // Everything else a test's GUI writes (a project's namespace and what it holds), by
  // path: enough to read back what was made.
  const other = new Map();
  const stats = {};
  const count = (kind) => { stats[kind] = (stats[kind] || 0) + 1; };

  const meta = (name, extra = {}) => ({
    name, namespace, uid: `uid-${name}`, resourceVersion: String(version++),
    creationTimestamp: new Date().toISOString(), ...extra,
  });

  // Every tenth session runs bash, an agent without hooks, as the GUI's
  // silence fallback is for; those a test names in CODEX run Codex.
  const agentOf = (i) => (codex.includes(i) ? "codex" : i % 10 === 9 ? "bash" : "claude");

  function claim(name, i, desired) {
    const agent = agentOf(i);
    return {
      apiVersion: "v1", kind: "PersistentVolumeClaim",
      metadata: meta(name, {
        labels: {[SELECTOR_LABEL]: "multigr8", [NOTE + "session"]: name, [NOTE + "agent"]: agent},
        annotations: {
          [NOTE + "agent"]: agent, [NOTE + "title"]: `Load ${i}`,
          [NOTE + "repo"]: `https://github.com/example/repo-${i % repos}`,
          [NOTE + "branch"]: `multigr8/load-${i}`, [NOTE + "desired"]: desired,
          [NOTE + "created"]: new Date(Date.now() - i * 1000).toISOString(),
          // With missions, sessions are dealt to them in turn.
          ...(missions ? {[NOTE + "mission"]: `mission-${i % missions}`} : {}),
        },
      }),
      spec: {accessModes: ["ReadWriteOnce"], resources: {requests: {storage: "1Gi"}}},
      status: {phase: "Bound"},
    };
  }

  function pod(name) {
    return {
      apiVersion: "v1", kind: "Pod",
      metadata: meta(name, {labels: {[SELECTOR_LABEL]: "multigr8", [NOTE + "session"]: name}, annotations: {}}),
      spec: {nodeName: "fake-node", containers: [{name: "agent", image: "fake"}]},
      status: {phase: "Running", containerStatuses: [{name: "agent", ready: true, state: {running: {}}}]},
    };
  }

  // Every event, so a watch from a resourceVersion gets what came after it, as a
  // real API server replays it.
  const history = [];
  function emit(resource, type, object) {
    const line = JSON.stringify({type, object}) + "\n";
    history.push({resource, version: Number(object.metadata.resourceVersion), line});
    for (const response of watchers[resource]) response.write(line);
  }

  // As Kubernetes's garbage collector: what OWNER owned goes with it, or with
  // propagationPolicy=Orphan, stays without the reference.
  function collectGarbage(owner, orphan) {
    for (const [resource, objects] of Object.entries(store)) {
      for (const object of [...objects.values()]) {
        const refs = object.metadata?.ownerReferences || [];
        if (!refs.some((r) => r.uid === owner.metadata.uid)) continue;
        if (orphan) {
          object.metadata.ownerReferences = refs.filter((r) => r.uid !== owner.metadata.uid);
          if (!object.metadata.ownerReferences.length) delete object.metadata.ownerReferences;
          put(resource, object, "MODIFIED");
        } else {
          objects.delete(object.metadata.name);
          emit(resource, "DELETED", object);
        }
      }
    }
  }

  function put(resource, object, type) {
    object.metadata.resourceVersion = String(version++);
    store[resource].set(object.metadata.name, object);
    emit(resource, type, object);
  }

  for (let m = 0; m < missions; m++) {
    const name = `mission-${m}`;
    store.missions.set(name, {apiVersion: "multigr8.gr8s.io/v1alpha1", kind: "Mission",
      metadata: meta(name), spec: {brief: `Mission number ${m}`, strategy: "solo"},
      // Its one session counted as made, so the GUI's controller makes none.
      status: {made: [`s-mission-${m}`]}});
  }
  for (let i = 0; i < sessions; i++) {
    const name = `${prefix}${String(i).padStart(4, "0")}`;
    const isRunning = i < running;
    store.persistentvolumeclaims.set(name, claim(name, i, isRunning ? "running" : "stopped"));
    if (isRunning) store.pods.set(name, pod(name));
  }

  // gr8s's Gr8Run controller, as far as the GUI sees it: each credential whose
  // Secret is there gets a stand-in, minted once, in the Gr8Run's status; one whose
  // Secret isn't is refused.
  let gr8runRefusal = null;   // a reason gr8s refuses every Gr8Run for, as a test sets it
  function reconcileGr8Run(run) {
    const kept = run.status?.credentials || [];
    const credentials = [], refused = gr8runRefusal ? [gr8runRefusal] : [];
    (run.spec.policy?.credentials || []).forEach((c, i) => {
      if (!store.secrets.has(c.secretRef?.name)) { refused.push(`credentials[${i}]: Secret ${c.secretRef?.name} is not in namespace ${namespace}`); return; }
      // A stored login: gr8s refreshes it in place, so there is no stand-in to publish.
      if (c.login) { credentials.push({index: i, login: c.login}); return; }
      // A key (sshKey, clientCertificate, signingKey): the sandbox holds nothing, so no stand-in.
      if (c.kind) return;
      const standIn = kept.find((k) => k.index === i)?.standIn || `${c.prefix || ""}gr8_${crypto.randomBytes(16).toString("hex")}`;
      credentials.push({index: i, standIn, ...(c.env ? {env: c.env} : {})});
    });
    run.status = {built: [], ...(credentials.length ? {credentials} : {}), ...(refused.length ? {refused} : {})};
  }

  function serveOther(request, response, url) {
    const path = url.pathname.replace(/\/$/, "");
    // Only what a project makes, outside the fake's own namespace, and never a watch:
    // a resource the fake doesn't serve there (AgentSessions) must stay not found.
    if (url.searchParams.get("watch") === "true" || path.includes(`/namespaces/${namespace}/`) ||
        !/\/namespaces\//.test(path)) {
      count(`other ${request.method}`);
      return notFound(response);
    }
    const collection = path.replace(/\/[^/]+$/, "");
    count(`${request.method} ${/\/namespaces\/[^/]+$/.test(path) ? "/api/v1/namespaces" : path.replace(/\/namespaces\/[^/]+\//, "/namespaces/NS/").replace(/\/[^/]+$/, "")}`);
    let body = "";
    request.on("data", (chunk) => { body += chunk; });
    request.on("end", () => {
      const children = (prefix) => [...other.entries()].filter(([key]) => key.startsWith(prefix + "/") && !key.slice(prefix.length + 1).includes("/"));
      if (request.method === "GET") {
        if (other.has(path)) return send(response, 200, other.get(path));
        const items = children(path);
        // A collection: a resource's plural, not a namespace whose name ends in s.
        return items.length || (/s$/.test(path) && !/\/namespaces\/[^/]+$/.test(path)) ? send(response, 200, {kind: "List", items: items.map(([, v]) => v)}) : notFound(response);
      }
      if (request.method === "POST") {
        const object = JSON.parse(body || "{}");
        const key = `${path}/${object.metadata?.name}`;
        if (other.has(key)) return send(response, 409, {kind: "Status", reason: "AlreadyExists", code: 409});
        other.set(key, object);
        return send(response, 201, object);
      }
      if (request.method === "PATCH") {
        const patch = JSON.parse(body || "{}");
        if (!other.has(path)) {
          if (!/apply-patch/.test(request.headers["content-type"] || "")) return notFound(response);
          other.set(path, patch);
        } else merge(other.get(path), patch);
        return send(response, 200, other.get(path));
      }
      if (request.method === "DELETE") {
        if (!other.has(path)) return notFound(response);
        const gone = other.get(path);
        other.delete(path);
        // A namespace takes what is in it.
        const namespace = /^\/api\/v1\/namespaces\/([^/]+)$/.exec(path)?.[1];
        if (namespace) for (const key of [...other.keys()]) if (key.includes(`/namespaces/${namespace}/`)) other.delete(key);
        return send(response, 200, gone);
      }
      notFound(response);
    });
  }

  const labelsMatch = (object, selector) => !selector || selector.split(",").every((term) => {
    const unlike = term.match(/^([^!=]+)!=(.*)$/);
    if (unlike) return object.metadata.labels?.[unlike[1]] !== unlike[2];
    const [key, value] = term.split("=");
    return object.metadata.labels?.[key] === value;
  });

  function merge(target, patch) {
    for (const [key, value] of Object.entries(patch)) {
      if (value === null) delete target[key];
      else if (typeof value === "object" && !Array.isArray(value) && typeof target[key] === "object" && target[key])
        merge(target[key], value);
      else target[key] = value;
    }
  }

  function send(response, status, body) {
    response.writeHead(status, {"Content-Type": "application/json"});
    response.end(JSON.stringify(body));
  }

  const notFound = (response) => send(response, 404, {kind: "Status", reason: "NotFound", code: 404, message: "not found"});

  const faults = [];
  const server = http.createServer((request, response) => {
    const url = new URL(request.url, "http://fake");
    if (url.pathname === "/fake/stats") return send(response, 200, {...stats});
    // A request a test said to fail, as an API server that answers 504 does.
    const fault = faults.find((f) => f.method === request.method && f.path.test(url.pathname));
    if (fault) {
      if (--fault.times <= 0) faults.splice(faults.indexOf(fault), 1);
      request.resume();
      return send(response, fault.status, {kind: "Status", status: "Failure", code: fault.status, message: fault.message});
    }
    let parts = url.pathname.split("/").filter(Boolean);
    // gr8s's flow stream, which a test feeds with flow() (a JSON line per flow).
    if (url.pathname === `/apis/gr8s.io/v1/namespaces/${namespace}/flows` && url.searchParams.get("watch") === "true") {
      count("watch flows");
      response.writeHead(200, {"Content-Type": "application/json"});
      response.flushHeaders();
      flowWatchers.add(response);
      response.on("close", () => flowWatchers.delete(response));
      return;
    }
    // With nodes: /api/v1/nodes, and every Pod at /api/v1/pods. Pods go to the
    // first node, as a scheduler that never refuses would put them.
    if (nodes && request.method === "GET" && url.pathname === "/api/v1/nodes") {
      count("list nodes");
      return send(response, 200, {kind: "NodeList", items: nodes.map((n) => ({
        metadata: {name: n.name, labels: n.labels || {}},
        status: {allocatable: {cpu: n.cpu, memory: n.memory}, conditions: [{type: "Ready", status: "True"}]}}))});
    }
    if (nodes && request.method === "GET" && url.pathname === "/api/v1/pods") {
      count("list all pods");
      return send(response, 200, {kind: "PodList", items: [...store.pods.values()]});
    }
    // /api/v1/namespaces/NS/RESOURCE[/NAME[/SUBRESOURCE]], or for Missions
    // /apis/multigr8.gr8s.io/v1alpha1/namespaces/NS/missions[/NAME[/status]]
    if (!missionsRoute && parts[1] === "multigr8.gr8s.io" && parts[5] === "missions") {
      count("missions not installed");
      return send(response, 404, {kind: "Status", code: 404, message: "route not found"});
    }
    if (parts[0] === "apis" && parts[1] === "multigr8.gr8s.io" && parts[2] === "v1alpha1" && parts[5] === "missions") {
      parts = ["api", "v1", ...parts.slice(3)];
    } else if (parts[0] === "apis" && parts[1] === "multigr8.gr8s.io" && parts[2] === "v1alpha1" && parts[5] === "projects") {
      parts = ["api", "v1", ...parts.slice(3)];
    } else if (parts[0] === "apis" && parts[1] === "gr8.gr8s.io" && parts[2] === "v1alpha1" && parts[5] === "gr8runs") {
      parts = ["api", "v1", ...parts.slice(3)];
    } else if (parts[5] === "missions" || parts[5] === "gr8runs" || parts[5] === "projects") {
      parts = [];
    }
    const core = parts[0] === "api" && parts[1] === "v1" && parts[2] === "namespaces" && parts[3] === namespace;
    const resource = core && parts[4];
    if (!store[resource]) return serveOther(request, response, url);
    const name = parts[5];
    // A Mission's status is patched like the Mission itself.
    if (parts[6] && !((resource === "missions" || resource === "projects") && parts[6] === "status")) {
      count(`${resource}/${parts[6]}`);
      return notFound(response);
    }
    let body = "";
    request.on("data", (chunk) => { body += chunk; });
    request.on("end", () => {
      if (request.method === "GET" && !name && url.searchParams.get("watch") === "true") {
        count(`watch ${resource}`);
        response.writeHead(200, {"Content-Type": "application/json"});
        response.flushHeaders();
        const since = Number(url.searchParams.get("resourceVersion") || 0);
        if (since) {
          for (const event of history) if (event.resource === resource && event.version > since) response.write(event.line);
        }
        watchers[resource].add(response);
        const timeout = Number(url.searchParams.get("timeoutSeconds") || 300);
        const timer = setTimeout(() => response.end(), timeout * 1000);
        // The response's close: the request's comes once its (empty) body is read.
        response.on("close", () => { clearTimeout(timer); watchers[resource].delete(response); });
        return;
      }
      if (request.method === "GET" && !name) {
        count(`list ${resource}`);
        return send(response, 200, {kind: "List", apiVersion: "v1", metadata: {resourceVersion: String(version)},
                                    items: [...store[resource].values()].filter((o) => labelsMatch(o, url.searchParams.get("labelSelector")))});
      }
      const existing = name && store[resource].get(name);
      if (request.method === "GET") {
        count(`get ${resource}`);
        return existing ? send(response, 200, existing) : notFound(response);
      }
      if (resource === "missions" && parts[6] !== "status" && ["POST", "PATCH"].includes(request.method)) {
        const sent = JSON.parse(body || "{}");
        const strategy = sent.spec?.strategy;
        if (strategy !== undefined && !missionSchema.strategies.includes(strategy)) {
          return send(response, 422, {kind: "Status", code: 422, reason: "Invalid",
            message: `spec.strategy: Unsupported value: "${strategy}"`});
        }
        for (const key of Object.keys(sent.spec || {})) if (!missionSchema.fields.has(key)) delete sent.spec[key];
        body = JSON.stringify(sent);
      }
      if (resource === "gr8runs" && ["POST", "PATCH"].includes(request.method)) {
        // As gr8s's Gr8Run validation has it (src/resources/gr8run-validation.lisp).
        const credentials = JSON.parse(body || "{}").spec?.policy?.credentials || [];
        const bad = credentials.findIndex((c) => c.prefix !== undefined && !/^[A-Za-z0-9_]{0,16}$/.test(c.prefix));
        if (bad >= 0) {
          return send(response, 422, {kind: "Status", code: 422, reason: "Invalid",
            message: `Gr8Run spec.policy.credentials[${bad}].prefix must be up to 16 letters, digits or _`});
        }
      }
      if (request.method === "PATCH") {
        count(`patch ${resource}`);
        const patch = JSON.parse(body || "{}");
        // Server-side apply makes what isn't there.
        if (!existing && /apply-patch/.test(request.headers["content-type"] || "")) {
          const object = {...patch, metadata: meta(name, patch.metadata)};
          if (resource === "gr8runs") reconcileGr8Run(object);
          put(resource, object, "ADDED");
          return send(response, 201, object);
        }
        if (!existing) return notFound(response);
        merge(existing, patch);
        // As a real API server counts them: a change to spec, not to status or metadata.
        if (patch.spec && parts[6] !== "status") existing.metadata.generation = (existing.metadata.generation || 1) + 1;
        if (resource === "gr8runs") reconcileGr8Run(existing);
        // A finalized object being deleted goes once its last finalizer does.
        if (existing.metadata.deletionTimestamp && !(existing.metadata.finalizers || []).length) {
          store[resource].delete(name);
          emit(resource, "DELETED", existing);
          return send(response, 200, existing);
        }
        put(resource, existing, "MODIFIED");
        return send(response, 200, existing);
      }
      if (request.method === "POST") {
        count(`create ${resource}`);
        const object = JSON.parse(body);
        const objectName = object.metadata.name ||
          (object.metadata.generateName || "x-") + Math.random().toString(36).slice(2, 7);
        if (store[resource].has(objectName)) return send(response, 409, {kind: "Status", reason: "AlreadyExists", code: 409});
        object.metadata = meta(objectName, object.metadata);
        object.metadata.name = objectName;
        object.metadata.generation = 1;
        if (resource === "pods") {
          object.status = pod(objectName).status;
          // As a node reports it: the agent's image by digest.
          const agent = (object.spec.containers || []).find((c) => c.name === "agent");
          if (agent) object.status.containerStatuses = [{name: "agent", ready: true, state: {running: {}},
            imageID: `${agent.image.replace(/[:@].*$/, "")}@sha256:${crypto.createHash("sha256").update(agent.image).digest("hex")}`}];
          // A fork's copier finishes at once.
          if (object.metadata.labels?.["multigr8.gr8s.io/fork-of"]) object.status = {phase: "Succeeded"};
          if (nodes) object.spec.nodeName = nodes[0].name;
        }
        put(resource, object, "ADDED");
        return send(response, 201, object);
      }
      if (request.method === "DELETE" && !name) {
        count(`deletecollection ${resource}`);
        for (const object of [...store[resource].values()]) {
          if (labelsMatch(object, url.searchParams.get("labelSelector"))) {
            store[resource].delete(object.metadata.name);
            emit(resource, "DELETED", object);
          }
        }
        return send(response, 200, {kind: "Status", status: "Success"});
      }
      if (request.method === "DELETE") {
        count(`delete ${resource}`);
        if (!existing) return notFound(response);
        if ((existing.metadata.finalizers || []).length) {
          existing.metadata.deletionTimestamp = new Date().toISOString();
          put(resource, existing, "MODIFIED");
          return send(response, 200, existing);
        }
        store[resource].delete(name);
        emit(resource, "DELETED", existing);
        collectGarbage(existing, url.searchParams.get("propagationPolicy") === "Orphan");
        return send(response, 200, existing);
      }
      count(`other ${request.method}`);
      notFound(response);
    });
  });

  // Exec, as far as the GUI's client needs it: the WebSocket upgrade, a Success on
  // the status channel, and a close. Each command is kept for tests to look at.
  const execs = [];
  let execOutput = () => "";   // what an exec prints, for tests that stand in for a command
  let busyExecs = 0;           // how many execs to come are refused with a 503
  const frame = (payload) => {
    const length = payload.length;
    const head = length < 126 ? Buffer.from([0x82, length])
      : length < 65536 ? Buffer.from([0x82, 126, length >> 8, length & 255])
      : Buffer.concat([Buffer.from([0x82, 127, 0, 0, 0, 0]), Buffer.from([(length >>> 24) & 255, (length >>> 16) & 255, (length >>> 8) & 255, length & 255])]);
    return Buffer.concat([head, payload]);
  };
  server.on("upgrade", (request, socket) => {
    socket.on("error", () => {});   // a client gone before the answer
    const url = new URL(request.url, "http://fake");
    const match = /^\/api\/v1\/namespaces\/[^/]+\/pods\/([^/]+)\/exec$/.exec(url.pathname);
    if (!match || !store.pods.has(match[1])) { socket.end("HTTP/1.1 404 Not Found\r\n\r\n"); return; }
    count("exec");
    // An API server busy for a moment, as gr8s's is while it checkpoints its store.
    if (busyExecs > 0) {
      busyExecs--;
      const body = JSON.stringify({kind: "Status", code: 503, reason: "ServiceUnavailable",
                                   message: "Application restore is blocking store access"});
      socket.end(`HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: ${body.length}\r\n\r\n${body}`);
      return;
    }
    const entry = {pod: match[1], command: url.searchParams.getAll("command")};
    execs.push(entry);
    const out = execOutput(entry) || "";
    const accept = crypto.createHash("sha1")
      .update(request.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
    socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                 `Sec-WebSocket-Accept: ${accept}\r\nSec-WebSocket-Protocol: v5.channel.k8s.io\r\n\r\n`);
    const status = Buffer.concat([Buffer.from([3]), Buffer.from(JSON.stringify({metadata: {}, status: "Success"}))]);
    const stdout = out ? frame(Buffer.concat([Buffer.from([1]), Buffer.from(out)])) : Buffer.alloc(0);
    socket.write(Buffer.concat([stdout, frame(status), Buffer.from([0x88, 0x00])]));
    socket.end();
  });

  return new Promise((resolve) => {
    server.listen(port, "127.0.0.1", () => {
      resolve({
        url: `http://127.0.0.1:${server.address().port}`,
        namespace,
        stats: () => ({...stats}),
        execs: () => [...execs],
        installMissions: () => { missionsRoute = true; },
        // What the GUI made outside the stores, by path (a project's namespace and its objects).
        other: (path) => other.get(path),
        setOther: (path, object) => other.set(path, object),
        otherPaths: () => [...other.keys()],
        // An object put straight into a store, as one made by someone else that the
        // GUI's watch hasn't delivered yet; and what a store holds now.
        refuseGr8Runs: (reason) => { gr8runRefusal = reason; },
        // Answer the next TIMES requests of METHOD to a path PATH matches with STATUS.
        fail: (method, path, {status = 504, times = 1, message = "The Raft leader was sent this request and did not answer"} = {}) => {
          faults.push({method, path, status, times, message});
        },
        putUnseen: (resource, object) => { store[resource].set(object.metadata.name, object); },
        // An object made by someone else, as the watch delivers it.
        put: (resource, object) => put(resource, object, store[resource].has(object.metadata.name) ? "MODIFIED" : "ADDED"),
        get: (resource, name) => store[resource].get(name),
        // A Secret in the fake namespace, its DATA as strings.
        secret: (name, data) => store.secrets.set(name, {apiVersion: "v1", kind: "Secret", metadata: meta(name),
          data: Object.fromEntries(Object.entries(data).map(([k, v]) => [k, Buffer.from(v).toString("base64")]))}),
        onExec: (f) => { execOutput = f; },
        busyExecs: (n) => { busyExecs = n; },
        // A flow, as gr8s streams them; resolves to how many watchers got it.
        flow: (flow) => { for (const r of flowWatchers) r.write(JSON.stringify(flow) + "\n"); return flowWatchers.size; },
        // The running sessions, with their agents.
        running: () => [...store.pods.keys()].map((name) => ({
          name, agent: store.persistentvolumeclaims.get(name)?.metadata.annotations[NOTE + "agent"],
        })),
        close: () => {
          for (const set of [...Object.values(watchers), flowWatchers]) for (const r of set) r.end();
          server.closeAllConnections?.();
          server.close();
        },
      });
    });
  });
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const arg = (flag, fallback) => {
    const i = process.argv.indexOf(flag);
    return i > 0 ? Number(process.argv[i + 1]) : fallback;
  };
  const fake = await startFakeKube({sessions: arg("--sessions", 100), running: arg("--running", undefined),
                                    port: arg("--port", 0)});
  console.log(`fake Kubernetes API on ${fake.url}, namespace ${fake.namespace}`);
}

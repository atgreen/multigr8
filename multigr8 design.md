# multigr8 design

Nov 30, 2026 · @Anthony Green

## Summary

multigr8 is a web GUI for running several coding agents at once on a gr8s cluster that stays on, so the agents keep working while your laptop is off. It runs as an ordinary workload on the cluster and creates one Pod per agent session through the Kubernetes API. Each session is a terminal you can open from any browser, leave, and come back to.

It is a new project and a sibling to gr8, not a replacement. gr8 keeps its current job: sandboxing an agent on your own machine, against your own files. multigr8 covers the case gr8 does not: agents on a remote machine, in containers, working on fresh clones.

The first draft was based on the gr8 and gr8s READMEs and docs. This revision checks it against the code, at gr8 `9254dd9` and gr8s `d1ce155a`. References like `egress-proxy.lisp:36` point into those trees. The answers are under Answered questions. What the code changed is folded into the sections below.

## Goals and non-goals

Goals:

- **Agents survive the laptop.** A session keeps running with no browser attached and can be reopened from any device.
- **Several agents at once.** One screen lists every session with its state, and shows several terminals side by side.
- **Real terminals.** Any CLI agent that runs in a terminal runs here unchanged. multigr8 does not wrap or reinterpret the agent's interface.
- **Safe to leave alone.** Each agent runs with default-deny egress, no cluster credentials, and no real secrets in its environment.
- **Tell me when I'm needed.** A session that finishes or waits for input raises a notification.
- **Personal scale.** One user, one small cluster. A single always-on machine is the reference setup.

Non-goals:

- **Changing gr8.** gr8 keeps its command line, its host-native Pods and its local use case.
- **Becoming part of the gr8s dashboard.** multigr8 is a separate application with its own repository and release cycle.
- **Multiple users and teams.** No tenancy, roles or shared sessions in the first version.
- **An editor.** Review happens as a diff and a pushed branch, not as an IDE in the browser.

## Architecture

The GUI is one Deployment that talks to the Kubernetes API with its own service account. Everything an agent does happens in a session Pod, and everything a session Pod sends leaves through gr8s egress policy.

&#91;embedded content: multigr8 architecture · GUI, session Pods, egress path\]

The browser reaches only the GUI. The GUI reaches only the Kubernetes API, and through it the session Pods. A session Pod reaches the GUI's hook endpoint and the outside hosts its profile allows, and nothing else.

The cluster is the database. Session metadata and state live on the Pods and claims, so the GUI is stateless and can be restarted or upgraded without touching a running agent. Flow history is the one exception; see Credentials and egress policy.

The GUI is written in Common Lisp, like gr8s. There is no client-go, so it carries its own small Kubernetes client: REST calls, watches, and an exec stream. This also lets it avoid the gr8s resize bug described under Terminals. gr8's policy and login code is Go under `internal/`, so multigr8 reimplements it. It produces the same object shapes, so agent profiles stay shareable.

## Sessions

A session is one Pod plus one PersistentVolumeClaim, both created by the GUI. The Pod carries the session's metadata as labels and annotations, so the GUI keeps no database of its own in the first version.

Lifecycle:

1. **Create.** You pick a repository, a branch name, an agent and a first prompt. The GUI creates the claim, then the Pod.
2. **Clone.** An init container clones the repository into the claim and checks out a new branch.
3. **Run.** The main container starts a tmux server and launches the agent inside it. The Pod stays up for as long as the tmux session exists.
4. **Attach and detach.** Opening the session in a browser attaches a terminal. Closing the tab detaches it and changes nothing in the Pod.
5. **Finish.** You review the diff, push the branch, and stop the session. Stopping deletes the Pod and keeps the claim.
6. **Delete.** Deleting the session removes the claim.

The claim is mounted as the agent's home directory, with the clone in a subdirectory. That keeps the agent's own conversation state on durable storage next to the code. If the node reboots, the GUI recreates the Pod on the same claim and resumes the agent's last conversation.

What gr8s's local-path storage does:

- **Where.** A claim is a directory, `/var/lib/gr8s/storage/pvc-<claim uid>`, mounted as a `hostPath` with node affinity (`storage-provisioner.lisp:108-111`). `--local-storage-path` moves it.
- **Restarts.** Nothing removes a volume directory except reclaim. No sweep runs at startup, and deleting a Pod never deletes data. A gr8s restart is covered by tests. A full node reboot is not, so milestone 1 tests it.
- **Delete.** The default class reclaims with `Delete`, which removes the directory once no Pod uses it. That is what step 6 wants. A class with `onDelete: retain` or `archive` keeps the data instead.
- **Ownership.** The directory is made mode 0777, so uid 1000 can write it. `fsGroup` is not applied to these volumes (`storage-volumes.lisp:278-281`). It is harmless in the sketch below, but it does nothing.

Sketch of the Pod. Image name and label prefix are placeholders.

```yaml
apiVersion: v1
kind: Pod
metadata:
  generateName: session-
  namespace: multigr8-agents
  labels:
    multigr8/session: "true"
    multigr8/agent: claude
    gr8s.io/gr8-ask: "true"      # the node holds refused hosts for approval
  annotations:
    multigr8/title: "Fix flaky raft test"
    multigr8/repo: "https://github.com/atgreen/gr8s"
    multigr8/branch: "multigr8/fix-flaky-raft-test"
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  enableServiceLinks: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 1000
    fsGroup: 1000
    seccompProfile:
      type: RuntimeDefault
  initContainers:
    - name: clone
      image: multigr8/agent:latest
      command: ["multigr8-clone"]
      volumeMounts:
        - name: home
          mountPath: /home/agent
  containers:
    - name: agent
      image: multigr8/agent:latest
      command: ["multigr8-session", "claude"]
      workingDir: /home/agent/work
      stdin: true
      tty: true
      securityContext:
        allowPrivilegeEscalation: false
        capabilities:
          drop: ["ALL"]
      resources:
        requests: {cpu: "500m", memory: 1Gi}
        limits: {cpu: "2", memory: 4Gi}
      volumeMounts:
        - name: home
          mountPath: /home/agent
        - name: egress-trust
          mountPath: /run/multigr8/trust
          readOnly: true
  volumes:
    - name: home
      persistentVolumeClaim:
        claimName: session-fix-flaky-raft-test
    - name: egress-trust          # the egress proxy's CA, as gr8 mounts it
      projected:
        sources:
          - clusterTrustBundle:
              name: gr8s-egress
              path: egress-ca.pem
              optional: true
```

`multigr8-session` is a small entrypoint in the image. It starts tmux detached with the agent as its first window, then waits until the tmux session ends. The resource figures are starting values to tune.

The entrypoint also sets up trust in the egress proxy's CA, as gr8 does (`view_linux.go:791-799`). It writes one bundle holding the system roots and the egress CA. It points `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, `CURL_CA_BUNDLE` and `GIT_SSL_CAINFO` at that bundle, and `NODE_EXTRA_CA_CERTS` at the CA alone. Pointing `SSL_CERT_FILE` at the CA alone would break every host without an injected credential.

## Terminals

The agent runs under tmux inside the Pod, and the browser is only a viewer. This is what lets a session outlive the tab that started it.

- **Attach.** The GUI opens a Kubernetes exec stream on the Pod running `tmux attach`, and relays it over a WebSocket to xterm.js in the browser.
- **Reconnect.** A dropped connection ends the exec stream and nothing else. Reopening the session runs `tmux attach` again and redraws the screen.
- **Scrollback.** tmux holds the history, so it is there after a reconnect and on a second device.
- **Resize.** Browser size changes go down the exec stream's resize channel. gr8s forwards a resize all the way to containerd. Over WebSocket, though, it reads only the lowercase keys `width` and `height` (`http.lisp:1057`). client-go sends `Width` and `Height`, so its resizes arrive as 0×0, and that probably includes `kubectl exec -it`. SPDY exec is not affected. multigr8's own client sends lowercase keys, and the bug is to be fixed in gr8s.
- **Long-lived streams.** The API server ends an upgraded connection after 4 hours with no traffic. Pings reset that timer, so the GUI pings. The node's hop to containerd never pings, and gr8s leaves containerd's `stream_idle_timeout` at its default, believed to be 4 hours. An idle attach may still be cut there. A node session that drops ends every exec with "Node disconnected". In both cases the GUI attaches again on its own, which tmux makes cheap.
- **Several viewers.** Laptop and phone can attach to the same session at once.
- **Phone.** The terminal needs an extra key row for Esc, Tab, Ctrl and arrows, since agent interfaces depend on them.

Kubernetes `attach` to the Pod's main process was the alternative. It needs no tmux in the image, but it replays nothing on reconnect and allows one useful viewer, so it does not meet the goal.

## Permissions and isolation

A program that can create Pods can take over the node unless it is fenced, so the GUI gets the narrowest grant that works and the agents get nothing.

Two namespaces keep the two apart: `multigr8` holds the GUI, and `multigr8-agents` holds the sessions.

What the GUI may do, in `multigr8-agents` only:

| Resource | Verbs | Why |
| --- | --- | --- |
| pods | create, get, list, watch, delete, patch | Start, show and stop sessions; label a refused host |
| pods/exec | get, create | Open terminals |
| pods/log | get | Show init and startup output |
| persistentvolumeclaims | create, get, list, delete | Workspaces |
| events | get, list, watch | Explain a session that will not start |
| secrets | create, delete | A session's credentials, written but never read back |
| securityprofiles (agents.kruise.io) | create, get, list, delete | Bind credentials to a session's Pod |
| flows (gr8s.io) | list, watch | Approvals and network history |

Beyond the namespace, it needs create, get, update and delete on `clusternetworkpolicies`, which are cluster-wide. They hold each session's allowed hosts and its approvals.

It cannot read Secrets, and it has no access to nodes, other namespaces or any other cluster-wide resource.

**ClusterNetworkPolicies are the weak point.** gr8s holds a gr8 user to policies that select only their own namespace's Pods, at Admin priority 10 or above. That check applies only to identities starting with `gr8:`. A ServiceAccount never gets it (`gr8-tenancy.lisp:229-233`). RBAC alone would let the GUI write a policy that opens egress for any Pod on the cluster. Two options: a CEL ValidatingAdmissionPolicy that limits the GUI's policies to subjects in `multigr8-agents`, or a gr8s change that extends the same scoping to named ServiceAccounts. The first can be done now.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: multigr8
---
apiVersion: v1
kind: Namespace
metadata:
  name: multigr8-agents
  labels:
    pod-security.kubernetes.io/enforce: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: multigr8
  namespace: multigr8
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: multigr8-sessions
  namespace: multigr8-agents
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["create", "get", "list", "watch", "delete", "patch"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["get", "create"]
  - apiGroups: [""]
    resources: ["pods/log"]
    verbs: ["get"]
  - apiGroups: [""]
    resources: ["persistentvolumeclaims"]
    verbs: ["create", "get", "list", "delete"]
  - apiGroups: [""]
    resources: ["events"]
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["create", "delete"]
  - apiGroups: ["agents.kruise.io"]
    resources: ["securityprofiles"]
    verbs: ["create", "get", "list", "delete"]
  - apiGroups: ["gr8s.io"]
    resources: ["flows"]
    verbs: ["list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: multigr8-sessions
  namespace: multigr8-agents
subjects:
  - kind: ServiceAccount
    name: multigr8
    namespace: multigr8
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: multigr8-sessions
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: multigr8-egress
rules:
  - apiGroups: ["policy.networking.k8s.io"]
    resources: ["clusternetworkpolicies"]
    verbs: ["create", "get", "update", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: multigr8-egress
subjects:
  - kind: ServiceAccount
    name: multigr8
    namespace: multigr8
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: multigr8-egress
---
apiVersion: v1
kind: ResourceQuota
metadata:
  name: sessions
  namespace: multigr8-agents
spec:
  hard:
    pods: "12"
    limits.cpu: "16"
    limits.memory: 32Gi
    persistentvolumeclaims: "30"
```

The quota numbers are placeholders for one mid-sized machine.

Three limits matter beyond the Role:

- **What a session Pod may be.** The `restricted` Pod Security level rules out privileged containers, host paths, host networking and root. Without it, the right to create Pods is the right to own the node.
- **Secrets by reference.** Anyone who can create a Pod in a namespace can mount any Secret in it. Keep only agent-facing Secrets in `multigr8-agents`, and nothing the GUI itself depends on.
- **Agents cannot reach the control plane.** Session Pods mount no service account token, and network policy denies them the API server and every in-cluster address except the GUI's hook endpoint.
- **Pod Security is enforced.** gr8s applies the `pod-security.kubernetes.io/enforce` namespace label with the real `restricted` profile (`pod-security-admission.lisp`). So the GUI's right to create Pods does not reach privileged ones.

## Credentials and egress policy

multigr8 should enforce nothing itself. The intent is that every control an agent is under comes from gr8s, the same way it does for gr8.

- **Egress.** `multigr8-agents` is default-deny. Each agent type has a profile naming the hostnames it needs: its model provider, the git host, and the package registries for the project's language.
- **Credentials.** A session needs two: a login for the agent's model provider and a git token that can push to one repository. Both live in Secrets. The Pod holds placeholders, and the egress proxy swaps in the real values for permitted requests.
- **Approvals.** A request to a hostname outside the profile is held, shown in the GUI, and allowed or refused from there.
- **Audit.** The session view links each session to its flow records: what it contacted and what was refused.

The point this rested on holds. All of these run in the gr8s node agent and select Pods by label. Nothing requires a gr8 Pod. The details for a container Pod follow.

**Default-deny must be written down.** A Pod that is not a gr8 sandbox is decided in this order: Admin rules, its NetworkPolicy, Baseline rules, then *allow* (`cluster-network-policy.lisp:573`). Only Pods labelled `gr8s.io/gr8-command` get a built-in deny-all at the end (`:439`). So multigr8 writes two things:

- an Admin-tier ClusterNetworkPolicy for each session, accepting its profile's hostnames;
- a NetworkPolicy in `multigr8-agents` that isolates every Pod's egress, allowing only DNS and the GUI's hook endpoint.

Admin rules come before NetworkPolicy, so the allowed hosts pass and everything else stops at the NetworkPolicy. A hostname allowlist also turns on synthetic DNS, so names outside the list do not resolve.

**Credentials work for container Pods.** A SecurityProfile is namespaced and selects Pods by `spec.selector` (`credential-injection.lisp:112`). The proxy finds the Pod by its source address, and no gr8 label is involved. For each credential, the GUI creates three things:

- a Secret holding the real token as `token`, with the annotation `gr8s.io/stand-in: gr8_<32 hex digits>` and, optionally, `gr8s.io/stand-in-expires`;
- a SecurityProfile rule of type `ApiKey` that names the hosts, and optionally the paths and methods;
- the stand-in itself, put in the Pod's environment.

The Secret must exist before the Pod, because a node receives Secrets with the Pod's assignment. A stand-in in any other form is ignored, and the rule then overwrites the header for every request. The mounted-token fallback is no longer needed.

**Model-provider logins** follow gr8's `--login`. A Secret holds the access token, refresh token and expiry. A SecurityProfile has an `OAuthRefresh` rule ahead of the `ApiKey` rule, so the proxy performs the refresh and the Pod never sees a real token (`logins.go:434-497`). The Pod's credentials file holds `gr8s-injected` placeholders at the token keys. Use a **separate login** for the cluster. A refresh token that rotates, shared by your laptop's gr8 and multigr8, is retired by whichever refreshes first. A long-lived token or an API key avoids the problem.

**TLS.** The proxy terminates TLS on a non-gr8 Pod only for hosts with an injected credential (`cluster-network-policy.lisp:404-418`). Other allowed hosts pass through, so their flows record the connection but not each request. Labelling session Pods `gr8s.io/gr8-command` would inspect every request and add the built-in deny-all. It also has side effects:

- every host then needs the CA;
- per-program checks against `/proc` are turned on;
- a SandboxProfile whose `commands` match the label's value applies to the Pod.

Leave the label off at first.

**Approvals are held for 60 seconds, not parked.** The Pod is labelled `gr8s.io/gr8-ask: "true"` and has a hostname allowlist. Its lookup of a refused name gets a synthetic address. The node holds the connection and emits a flow event with verdict `PENDING` and the host in `l7.host`.

- **To allow,** add the host to the session's ClusterNetworkPolicy.
- **To refuse,** label the Pod `gr8s.io/refuse-<first 16 hex digits of sha256(host)>`, as gr8 does (`ask.go:359-409`).

The hold is a fixed 60 seconds in the proxy, with no setting. Since `d1ce155a`, a hold is refused at once when no Pod-named flow can be published. Someone answering from a phone will often miss 60 seconds. There are two ways to handle that:

- treat a late approval as "allowed from now on", and tell the agent, as gr8 does, that a refused host can be asked for again;
- change gr8s so the hold can be lengthened.

**Audit needs storage.** `/apis/gr8s.io/v1/namespaces/multigr8-agents/flows?watch=true` streams flows. Its only parameter is `watch`, so the GUI filters by Pod itself. Each node keeps only its last 4,096 flows, in memory (`flows.lisp:16`). The GUI's flow watch drives approvals and also records each session's history, so the GUI keeps one small store after all. Sending the same events to an OTLP collector is the alternative.

## Notifications

Session state comes from the agent's own hooks, with terminal silence as the fallback for agents that have none.

| State | Meaning | Source |
| --- | --- | --- |
| Starting | Pod scheduled, clone in progress | Pod phase |
| Working | Agent is producing output | Hook, or recent terminal output |
| Needs you | Agent is waiting at a prompt, or an egress request is parked | Hook, or silence at a prompt; pending approval |
| Finished | Agent reports the task done | Stop hook |
| Stopped | Pod deleted, workspace kept | GUI action |
| Failed | Pod exited with an error | Pod phase |

- **Hooks.** The agent image configures each supported agent to post to the GUI when it stops or asks for input. Claude Code has `Stop` and `Notification` hooks; the latter fires at a permission prompt or when it waits for input. Codex has `notify`, which runs a program when a turn completes. Other agents use the silence fallback. Each session gets its own token, so one agent cannot report for another. The hook configuration lives on the agent's own volume, where the agent can change it. The token limits any false report to the agent's own session.
- **One opening in the network policy.** The hook endpoint is the only in-cluster address a session Pod may reach. It accepts a state change and nothing else.
- **Delivery.** The GUI sends a web push when a session enters Needs you or Finished. Web push on a phone requires installing the GUI to the home screen. A plain webhook target, such as an ntfy topic, is a simpler alternative.
- **Persistence.** State is written back to the Pod as an annotation, so it survives a GUI restart.

## Access

The GUI hands out terminals, so it is reachable only over a private network and only after login.

- **Exposure.** A Service and a Gateway API route inside the cluster, with TLS. The gateway listens on a WireGuard or Tailscale address, not a public one.
- **Login.** One user. A passkey is the simplest fit; an OIDC provider is the alternative if you already run one.
- **WebSocket origin check.** The terminal endpoint must reject connections whose Origin is not the GUI's own. Without this, any web page open in your browser could attach to a session.
- **Session cookies.** Marked Secure, HttpOnly and SameSite=Strict.
- **Devices.** Laptop and phone both join the private network. Nothing else is installed on either.

## Relationship to gr8 and gr8s

gr8 and multigr8 are two front ends on the same substrate, and neither depends on the other.

|  | gr8 | multigr8 |
| --- | --- | --- |
| Where it runs | Your own machine | A cluster that stays on |
| Interface | Command line | Web GUI |
| Pod kind | Host-native processes | Container from an agent image |
| Files | Your working tree, in place | A fresh clone on a volume |
| Filesystem control | Landlock rules | The container's own root filesystem |
| Result | Changes in your tree, with undo | A pushed branch |
| Lifetime | While you run it | Until you stop it |

Shared, and owned by gr8s: the egress policy and dataplane, Secrets, the credential proxy, flow records, and the dashboard for inspecting any of it.

Worth sharing between the two front ends: agent profiles. One definition of what Claude Code or Codex needs to reach should serve a local gr8 run and a multigr8 session alike.

Enforcement already lives in gr8s, so gr8 needs no changes for multigr8 to exist. What does not live in gr8s is the compiler that turns a policy file into Secrets, stand-ins, SecurityProfiles and ClusterNetworkPolicies. That code is in gr8's `internal/client`. multigr8 reimplements it in Lisp with the same object shapes. Moving it into gr8s would give both front ends one copy.

Changes worth making in gr8s, none of them blocking:

- Read resize keys over WebSocket without regard to case.
- Extend the `gr8:` ClusterNetworkPolicy scoping to named ServiceAccounts.
- Allow a longer approval hold.

## Answered questions

These were answered from the code at the commits named in the Summary.

- [x] **Do the credential proxy, synthetic DNS and hostname approval live in gr8s or in gr8, and do they apply to container Pods?** In gr8s, and yes. Container Pods are allowed by default, so multigr8 writes its own deny. TLS is terminated only for hosts with an injected credential.
- [x] **Does gr8s enforce the Pod Security `restricted` level from a namespace label?** Yes.
- [x] **Is a parked egress request visible through the API, so the GUI can list and answer it?** Yes, as `PENDING` flow events, answered through a ClusterNetworkPolicy or a refuse label. The hold is a fixed 60 seconds.
- [x] **Does exec over WebSocket in gr8s support terminal resize and long-lived streams?** Resize works over SPDY, and over WebSocket only with lowercase keys. That is a gr8s bug that breaks client-go. Streams are cut after 4 hours idle unless pinged. The hop to containerd may cut idle streams too.
- [x] **Does local-path storage on a single node bring a claim back intact after a reboot?** By the code, yes: nothing removes a directory except reclaim. Not yet shown on a real reboot.
- [x] **Can flow records be filtered by Pod, so a session can show its own network history?** By namespace only, so the GUI filters by Pod. Only the last 4,096 flows per node are kept, in memory, so the GUI must store history.
- [x] **Which agents expose stop and needs-input hooks, and which need the silence fallback?** Claude Code has `Stop` and `Notification`. Codex has `notify` for a finished turn. The rest use the fallback.
- [x] **How does each agent log in on a headless machine, and can that login be expressed as a placeholder credential?** As gr8's logins do it: a Secret plus a SecurityProfile with an `OAuthRefresh` rule, and placeholders in the credentials file. It works for any selected Pod. Use a separate login for the cluster.

## Open questions

Decisions:

- [ ] Approvals: accept that a late approval applies only to later attempts, or change gr8s to hold longer?
- [ ] ClusterNetworkPolicy scoping: a CEL admission policy in multigr8's manifests, or the gr8s change?
- [ ] Flow history: a small store in the GUI, or an OTLP collector?

To prove in milestone 1 or 4:

- [ ] A claim's data survives a real node reboot.
- [ ] An idle `tmux attach` lasts more than 4 hours, or the GUI's reattach hides the cut.
- [ ] `restricted` Pod Security admits the ClusterTrustBundle projection.
- [ ] An OAuth refresh works for a Pod captured by a SecurityProfile without synthetic DNS.

## Milestones

Each step is usable on its own, and the first one tests the assumption everything else rests on.

Status, 2026-12-01: all eight are built. Steps 1 to 3 and 5 to 7 were run end to end on gr8s from inside a gr8 sandbox (`tests/e2e*.mjs`), with sessions on two nodes. What a sandbox can't do is left to run on a cluster you administer: the fencing objects of step 4 against live gr8s (ClusterNetworkPolicies, stand-in credentials, approvals from real flows), the admission policy, the AgentSession controller of step 8, the images, and a node reboot. The README lists what was verified.

1. **Proof by hand.** Apply the manifests with kubectl, start one session Pod, attach with `kubectl exec`, detach, reboot the laptop, reattach. Reboot the cluster's node, and check that the claim and the conversation come back. No GUI yet. Until gr8s is fixed, `kubectl exec -it` may not resize the terminal.
2. **One terminal in a browser.** A minimal GUI that lists session Pods and attaches xterm.js to one of them.
3. **Create and stop.** The new-session form, the clone step, stop and delete.
4. **Fenced.** Default-deny egress with an agent profile, the egress CA in the image, placeholder credentials and a cluster login, and approvals from the GUI. From here sessions can be left unattended.
5. **Many at once.** The session rail with live state, and split panes.
6. **Notifications.** Agent hooks, the Needs you state, and push to the phone.
7. **Review.** Diff view, push the branch, and the session's network history.
8. **Later.** An `AgentSession` custom resource with a controller, queued and scheduled sessions, and a second node for heavier work.

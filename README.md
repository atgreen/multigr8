# multigr8

Run several coding agents at once on a [gr8s](https://github.com/atgreen/gr8s)
cluster that stays on, and watch them from any browser.

Each agent runs in a session: a Pod with a fresh clone of a repository on its
own volume, under tmux. The browser is only a viewer, so a session keeps going
with no tab open, and laptop and phone can attach to the same one. gr8s fences
every session as it fences a [gr8](https://github.com/atgreen/gr8) run: the
hosts it may reach, credentials it never holds, and a record of every
connection.

multigr8 is a sibling of gr8. gr8 sandboxes an agent on your own machine
against your own files; multigr8 runs agents on a remote machine, in
containers, on fresh clones, and hands you back a pushed branch. See
[the design](multigr8%20design.md).

## What it does

- **Sessions.** Pick an agent (Claude Code, Codex, or a shell), a repository,
  a new branch and a first prompt. Stop keeps the workspace; Start resumes the
  agent's last conversation on it. A session lost with its node is made again.
- **Terminals.** xterm.js relayed to `tmux attach` over a Kubernetes exec
  stream: one, two or four panes, and a key row (Esc, Tab, Ctrl, arrows) on a
  phone.
- **State at a glance.** Working, Needs you, Finished, Queued, Stopped, Failed,
  from the agents' own hooks (Claude Code's Stop and Notification, Codex's
  notify), or from terminal silence for agents without them.
- **Approvals.** A session that reaches for a host outside its profile is held
  by gr8s, and the GUI asks you to allow or refuse it. *Allow everywhere* adds
  the host to the hosts every session may reach: the ConfigMap `multigr8-hosts`,
  one name a line, which Settings › Network edits. A session keeps its own
  answers, refusals too, across restarts.
- **Notifications.** A tab shows a browser notification; with no tab open, an
  [ntfy](https://ntfy.sh) topic or any webhook gets a post.
- **Review.** The diff since the branch left the remote's default branch,
  committed or not, then Push. Each session keeps its network history.
- **Queue, schedule, sizes.** At most `MULTIGR8_MAX_RUNNING` sessions run;
  more wait. A session can start at a set time. Size classes give a session
  more CPU and memory and pin it to a bigger node.
- **AgentSession.** Declare a session with `kubectl apply`; the GUI runs it and
  reports in `status`.

## Install

You need a gr8s cluster you administer, and the two images, which CI publishes
to `ghcr.io/atgreen/multigr8` and `ghcr.io/atgreen/multigr8-agent` (or build
them with `make images`).

```sh
kubectl apply -k deploy/

# The GUI's key and your password.
kubectl -n multigr8 create secret generic multigr8 \
  --from-literal=secret="$(head -c 32 /dev/urandom | base64)" \
  --from-literal=password-hash="$(podman run --rm -i ghcr.io/atgreen/multigr8 hash-password)" \
  --from-literal=notify-url=https://ntfy.sh/your-private-topic   # optional

# Real tokens. Sessions get stand-ins; the egress proxy swaps these in.
kubectl -n multigr8 create secret generic multigr8-credentials \
  --from-literal=claude-oauth-token="$(claude setup-token)" \
  --from-literal=git-github.com=github_pat_...   # fine-grained, for the repos agents push to
```

A session's GitHub token goes to its own repository over git and the REST API,
and to GitHub's GraphQL API, which `gh pr create` and most of `gh pr` and
`gh issue` use. GraphQL names its repositories in the request body, so the
egress proxy can't keep it to one: there the token's own scope is the limit.
Make it a fine-grained token for just the repositories agents work on.

**SSH servers.** Agents can run commands on servers you choose, with a key they never
hold. In *Credentials…*, under *SSH servers*, give the server's name, port and login
user, a private key with no passphrase, and its `known_hosts`: `ssh-keygen -F HOST`
from a machine that has logged in, or what `ssh-keyscan HOST` prints, checked against
the server. Make each one available to every session, or only to the sessions of the
projects you choose. The key goes into the credentials Secret as `ssh-HOST`, and the
rest goes in an annotation beside it. A session it is for gets a Gr8Run credential of
kind `sshKey`, and `ssh HOST COMMAND` from it goes through gr8s's egress bastion. The
bastion checks the server's host key against your `known_hosts`, logs in with the key,
and relays the command; from gr8s v1.38.0-gr8s.2 it also gives `ssh HOST` an
interactive shell with a terminal. It forwards nothing: no ports, agent or sftp, so
`rsync -e ssh` and `scp -O` copy files but plain `scp` doesn't. The session trusts the
bastion's host certificates through `~/.ssh/gr8s-egress-ca`, which `~/.ssh/config`
names. Use a key made for this alone, and restrict it on the server in
`authorized_keys`. A change reaches new sessions, not running ones.

Set `MULTIGR8_ORIGIN` and `MULTIGR8_PUBLIC_URL` in `deploy/gui.yaml` to the
address you will open, and expose the GUI on a private network only; see
`deploy/gateway.yaml.example`. It hands out terminals.

**Projects.** The first session on a repository makes its project (*New project…*
in the palette makes one without). Each project owns a namespace, `mg8-NAME`, with
Pod Security `baseline` (KubeVirt's launcher Pod needs it), a quota and a
NetworkPolicy keeping it to itself and the sessions, and a ServiceAccount, `agent`,
bound to the ClusterRole `multigr8-project-agent`: workloads and KubeVirt VMs, no
RBAC, no reading Secrets. A VM counts against the quota with KubeVirt's overhead: a
2-CPU, 2Gi guest takes about 0.2 CPU and 2.4Gi of requests, 2 CPUs and 4.6Gi of
limits. Sessions stay in
the sessions' namespace, and act in their project's as its ServiceAccount: with gr8s
egress, each session's Gr8Run names the namespace, which grants it
(`gr8.gr8s.io/gr8runs-from`), gr8s puts the account's token on the session's requests
to `kubernetes.gr8s.internal`, and the session's kubeconfig holds only a placeholder.
Every session starts from an image: the one New session names, else its project's
default, else the GUI's; its claim keeps the digest it ran. *Archive* stops a project's sessions and scales its
workloads to zero; *Delete* lists what is in the namespace, then removes it.

**Buckets.** With `MULTIGR8_S3_ENDPOINT` set to the cluster's S3 service (RustFS,
MinIO or another with STS), each project also gets a bucket named as its
namespace. Its sessions get keys for that bucket alone, minted by the service's
STS `AssumeRole` with a policy for the bucket, for at most 12 hours. The GUI
writes each session's key into its container through the cluster's API, outside
its home, and a new one two hours before it ends; `aws`, the AWS SDKs and
`rclone` (remote `s3:`) find the endpoint and read the key themselves
(`credential_process`). A session never connects to the GUI for it. The admin key
is `s3-access-key` and `s3-secret-key` in the credentials Secret. Sessions reach
the service as `s3.gr8s.internal:9000`, the Service labelled `gr8s.io/s3: "true"`
(gr8s v1.37.2-gr8s.27 and later).

**Container images.** Agents build images with `multigr8-build -t NAME[:TAG]
[DIR]`, which they're told of when `MULTIGR8_BUILD_REGISTRY` is set. A build runs in
a Pod of its own beside the session (gr8's sandbox forbids the mounts a `RUN` step
needs): in its own user namespace, root only there, under the node seccomp profile in
`deploy/seccomp` (install it on every node), seeing only the build's directory,
read-only. gr8s fences it with the session's hosts, so a host a `RUN` step wants
waits in the inbox like the agent's own, and the image goes to
`REGISTRY/PROJECT/NAME:TAG` with the push credential `registry-HOST` (`USER:PASSWORD`)
put on by gr8s. Builders need Pod Security `baseline` in the sessions' namespace;
sessions themselves stay `restricted`. gr8s won't give a fenced Pod a name whose
addresses are all the cluster's own, so a registry in the cluster is reached as
`registry.gr8s.internal` (gr8s v1.37.2-gr8s.25 or later): label its Service
`gr8s.io/registry=true`, annotate it `gr8s.io/registry-server-name=` the name its
certificate (from the cluster CA) is for, and set `MULTIGR8_BUILD_REGISTRY` to
`registry.gr8s.internal:PORT`, with the credential `registry-registry.gr8s.internal`.

**A second install on the same cluster** (for another person): copy
`deploy-instance` (`cp -r deploy-instance deploy-NAME`), set its two names in
`instance.yaml` (the GUI's namespace, with the sessions in `NAMESPACE-agents`, and
the prefix of its projects' namespaces), and `kubectl apply -k deploy-NAME`. Then
create its Secrets as above, in its own namespace, with that person's own
subscription, and expose it at its own address. Each install acts only on its own project
namespaces: a project whose namespace another install holds shows *Conflict* and
leaves that namespace alone. The CRDs and ClusterRoles are shared; each install
has its own ClusterRoleBindings.

**Log in once.** With gr8s egress, choose *Log in to claude once* (or codex) in the
palette: a session starts in which you log the agent in as usual, then *Save this
session's login*. The tokens go to the Secret `multigr8-login-AGENT`, which gr8s
refreshes in place, and every later session of that agent starts with the agent's
login file holding placeholders: gr8s puts the real token on its requests, and a
refresh in one session renews it for all. *Forget* removes it. This replaces
`claude-oauth-token` for that agent.

Credential keys: `claude-oauth-token` (a long-lived token from
`claude setup-token`) and `git-HOST` for each git host. Agents run on
subscriptions only: API keys (`anthropic-api-key`, `openai-api-key`) are
ignored, with a warning in the GUI's log. Spend is the agent's own estimate at
API prices, not a bill. A GitHub token is narrowed to the session's own
repository by path. Use logins for multigr8 that your laptop's gr8 doesn't
share: a refresh in one place retires the other's refresh token.

### What the install sets up

| Object | Why |
|---|---|
| Namespaces `multigr8`, `multigr8-agents`, Pod Security `restricted` | The right to create Pods is not the right to own the node |
| Role in `multigr8-agents` | Pods, exec, claims, events; Secrets write-only; Gr8Runs; flows |
| NetworkPolicy `sessions-default-deny` | A Pod that is not a gr8 sandbox is otherwise allowed everywhere; sessions reach DNS and the GUI's hook port, and their own policy's hosts |
| Service `multigr8-hooks` (port 8081) | The one thing of the GUI a session can reach |
| CRD `AgentSession` | Sessions as objects |

## Configuration

The GUI reads its environment.

| Variable | Default | Meaning |
|---|---|---|
| `MULTIGR8_NAMESPACE` | `multigr8-agents` in a cluster | Where sessions run |
| `MULTIGR8_IMAGE` | `ghcr.io/atgreen/multigr8-agent:latest` | The session image: Fedora 44 with Claude Code, Codex, git, gh, Emacs (emacs-nox), kubectl, helm, SBCL, ocicl, icl, Python 3.14 (pip, uv, pytest), OpenJDK 25 (Maven), Node.js 24 (TypeScript), and C and C++ toolchains (gcc, clang, gdb, autotools, DejaGnu: enough to build and test libffi); `make images check-image` |
| `MULTIGR8_EGRESS` | `gr8s` | `gr8s` fences sessions, declaring each one's run as a Gr8Run that gr8s builds the policy from (a gr8s that knows Gr8Run); `none` leaves them to the namespace |
| `MULTIGR8_GR8_IMAGE` | | The gr8 image, pinned by digest: each session's agent runs under `gr8 --in-pod` (Landlock, PID 1, gr8's sandbox context) |
| `MULTIGR8_GR8_MOUNT` | `copy` | `copy`: an init container copies gr8 into an emptyDir (Pod Security `restricted` allows no image volume); `image`: mount the image as a volume |
| `MULTIGR8_CREDENTIALS` | `multigr8-credentials` beside the sessions | `NAMESPACE/SECRET` holding the real tokens; set them from the palette's *Credentials…*, which writes them in and never shows them again |
| `MULTIGR8_SECRET` | | Key for hook tokens and cookies; must outlive the Pod |
| `MULTIGR8_PASSWORD_HASH` | | From `multigr8 hash-password` |
| `MULTIGR8_ORIGIN` | the request's Host | The GUI's own origin, for the cross-origin checks |
| `MULTIGR8_HOOK_PORT`, `MULTIGR8_HOOK_URL` | | Where sessions post their state. Without a URL, sessions append their events to a file in their home and the GUI follows it through the cluster's API: nothing in the cluster connects to the GUI, at the cost of one exec stream per running session. Builds and S3 keys work either way |
| `MULTIGR8_NOTIFY_URL`, `MULTIGR8_PUBLIC_URL` | | Webhook for notifications, and where they link |
| `MULTIGR8_MAX_RUNNING` | no limit | Sessions beyond this wait in a queue |
| `MULTIGR8_USAGE_CEILING` | `90` | While the subscription's 5-hour usage is at or above this percent, queued sessions wait; a mission may set a lower `usageCeiling` |
| `MULTIGR8_GITHUB_TOKEN` | | The operator's GitHub token for checks, pull requests and merges, if not git-github.com in the credentials Secret; sessions never hold it |
| `MULTIGR8_ALERT_HOOK_REFUSALS` | `30` | Hook requests refused in a minute that raise an alert through the notification channel |
| `MULTIGR8_DISCARD_HOURS` | `24` | How long the takes of a best-of-N mission not kept stay before they are deleted |
| `MULTIGR8_STUCK_MINUTES` | `10` | A working session whose screen doesn't change, and that makes no tool call, for this long is stuck |
| `MULTIGR8_SIZES` | | `{"large": {"cpu": "8", "memory": "16Gi", "nodeSelector": {...}}}` |
| `MULTIGR8_STORAGE`, `MULTIGR8_STORAGE_CLASS` | `10Gi` | Each session's volume |
| `MULTIGR8_CPU_REQUEST` … `MULTIGR8_MEMORY_LIMIT` | `500m`, `1Gi`, `2`, `4Gi` | The standard size |
| `MULTIGR8_DATA` | | Flow history (and the key, if none is given) |
| `MULTIGR8_CLUSTERS` | | A JSON file of further clusters sessions run on (see *More than one cluster*) |
| `MULTIGR8_CLUSTER_NAME` | `home` | What the GUI's own cluster is called beside them |

### More than one cluster

One GUI can run sessions on other clusters too, a cloud cluster beside the
homelab say. It only connects out, to each cluster's API: nothing in another
cluster connects back. Its sessions report through their event files, and get
their S3 keys and build results written in, all through the API.
`MULTIGR8_CLUSTERS` names a JSON list:

```json
[{"name": "cloud", "kubeconfig": "/etc/multigr8/cloud.kubeconfig", "namespace": "multigr8-agents",
  "image": "ghcr.io/atgreen/multigr8-agent:latest", "egress": "gr8s"}]
```

Each entry needs `name`, `kubeconfig` (its current context is used) and
`namespace`. It may set `image`, `toolkit`, `toolkitImage`, `gr8Image`,
`gr8Mount`, `egress`, `buildRegistry`, `s3Endpoint`, `s3SessionEndpoint`,
`builderImage`, `storage`, `storageClass`, `cpuRequest`, `memoryRequest`,
`cpuLimit` and `memoryLimit`. Anything it leaves out is as the GUI's own
cluster has it. An unknown key stops the GUI.

A cluster that can't reach the GUI's own registry pulls from one it can:
`make push-images REGISTRY=...` builds and pushes the images there, and its
entry names them. A registry that needs credentials takes `imagePullSecrets`,
Secrets in that namespace that you keep. For Amazon ECR, whose pull tokens last
12 hours, `"ecr": {"secret": "ecr-pull", "region": "eu-west-1"}` has the GUI
keep that Secret itself: every six hours it asks ECR for a token, with the AWS
key `ecr-NAME` (`ACCESS_KEY_ID:SECRET_ACCESS_KEY`) in the credentials Secret.
Give that IAM user nothing but `ecr:GetAuthorizationToken` and pulls. The key
stays with the GUI. A refresh that fails shows on the health page.

Another cluster has no buckets unless its entry names an S3 service. It never
uses the GUI's own cluster's, and it doesn't use the GUI's own registry for
builds either. It can use a store of its own, RustFS behind
`s3.gr8s.internal`: set `s3Endpoint` and the admin key `s3-admin-NAME`
(`ACCESS:SECRET`) in the credentials Secret. It can also use its cloud
provider's, if that has AWS's STS `AssumeRole`. For AWS that means:

```json
"s3Endpoint": "https://s3.eu-west-1.amazonaws.com", "s3SessionEndpoint": "https://s3.eu-west-1.amazonaws.com",
"s3StsEndpoint": "https://sts.eu-west-1.amazonaws.com", "s3Region": "eu-west-1",
"s3RoleArn": "arn:aws:iam::ACCOUNT:role/multigr8-session", "s3BucketPrefix": "acme-", "s3KeySeconds": 3600
```

The admin key's IAM user may create `acme-mg8-*` buckets and assume that role.
The role may use those buckets. Each session's key is that role, narrowed by a
session policy to its project's bucket alone, for `s3KeySeconds`, and renewed
before it ends. The prefix makes the bucket names your own, since AWS bucket
names are global. Providers without STS (Google Cloud Storage's HMAC keys, R2)
can't narrow a key to one bucket, so they aren't offered. Leave S3 out for such
a cluster.

The GUI's own state stays on its own cluster: missions, projects, templates,
lessons, logins, passkeys, notifications, credentials and the hosts every
session may reach. Each session is listed with its cluster. A cluster that
can't be reached shows its sessions as Unknown, and the others carry on.
Whatever a cluster says is treated as untrusted. A session belongs to the
cluster that first reported it, and no other cluster can take over one of the
GUI's own cluster's sessions by naming it. Give the GUI the rights there that
`deploy/rbac.yaml` gives it at home, not cluster-admin.
[docs/remote-clusters.md](docs/remote-clusters.md) shows how to reach a cloud
cluster over an outbound `ssh -L` tunnel, and what a compromised one could and
couldn't do.

An AgentSession:

```yaml
apiVersion: multigr8.gr8s.io/v1alpha1
kind: AgentSession
metadata: {name: fix-flaky-test, namespace: multigr8-agents}
spec:
  agent: claude
  repo: https://github.com/atgreen/gr8s
  branch: multigr8/fix-flaky-test
  prompt: Find out why the raft election test fails one run in twenty, and fix it.
  hosts: [ghcr.io]
  size: large
  running: true
```

## Development

multigr8 is Common Lisp (SBCL), with a few small dependencies.

```sh
scripts/fetch-deps.sh          # dependencies into vendor/, from GitHub
make test                      # unit and server tests
make build                     # build/multigr8, one executable
```

Against any namespace you can make Pods in, with no install and no agent image:

```sh
make toolkit                   # tmux and the session scripts, as a ConfigMap
scripts/dev-serve.sh           # the GUI on 127.0.0.1:8080, no login, no fencing
node tests/e2e.mjs             # sessions, terminals, hooks, review, stop and start
node tests/e2e-notify.mjs      # with MULTIGR8_NOTIFY_URL=http://127.0.0.1:9999/x MULTIGR8_HOOK_PORT=8081
node tests/e2e-queue.mjs       # with MULTIGR8_MAX_RUNNING=2 and a "pinned" size
```

With no cluster at all, a load test checks the PRD's scale targets against a
fake API (`docs/prd.md`):

```sh
node tests/scale.mjs --sessions 1000 --running 100   # PASS or FAIL per target
node tests/terminals.mjs                             # terminal sockets follow the panes
node tests/missions.mjs                              # Missions in the API and event stream
node tests/navigator.mjs                             # the sidebar's counts at 1,000 sessions
node tests/wall.mjs                                  # a mission's sessions as tiles
node tests/new-mission.mjs                           # the New mission dialog
node tests/views.mjs                                 # tags and saved views
node tests/live-lines.mjs                            # what each agent is doing, on its tile
node tests/screens.mjs                               # screens pushed from the Pod, on hover
node tests/stuck.mjs                                 # a session that stops moving shows as stuck
node tests/timeline.mjs                              # what happened, in order, beside the terminal
node tests/inbox.mjs                                 # the Inbox, cleared by keyboard
node tests/bulk.mjs                                  # bulk actions and broadcast
node tests/palette.mjs                               # Ctrl+K
node tests/phone.mjs                                 # the phone layout
node tests/review.mjs                                # the review queue
node tests/pull-requests.mjs                         # Open PR and Merge, against a GitHub stand-in
node tests/compare.mjs                               # best of N: compare and keep one
node tests/overlap.mjs                               # sessions that changed the same files
node tests/pipeline.mjs                              # a plan session, then one per item of its plan
node tests/caps.mjs                                  # per-mission caps, and priority in the queue
node tests/backlog.mjs                               # a list worked through a few at a time
node tests/schedule.mjs                              # scheduled missions: a dated run when due
node tests/spend.mjs                                 # spend reported by agents, per session and mission
node tests/ceiling.mjs                               # above the 5-hour usage ceiling the queue holds; a mission's lower one holds only it
node tests/capacity.mjs                              # sessions start only where they fit a node
node tests/health.mjs                                # the health page, and one alert for a burst of bad hooks
node tests/spend-days.mjs                            # a daily ledger of reported spend
node tests/scale-review.mjs                          # Review with 30 finished of 100 in one project: git asked once each
node tests/refusals.mjs                              # held or refused hosts explained on the session's tmux status line
node tests/templates.mjs                             # save a mission or session as a template, make it again in one step
node tests/audit.mjs                                 # every action on a session as an Event, in its timeline and history
node tests/lessons.mjs                               # a lesson kept from Send back reaches the next session in the project
node tests/search.mjs                                # search everywhere, among 100 sessions, from the palette
node tests/fork.mjs                                  # fork a session onto a copy of its claim
node tests/rewind.mjs                                # snapshots at each finished turn, and rewinding to one
node tests/login.mjs                                 # password login in a real browser
node tests/passkeys.mjs                              # add a passkey, then log in with it (Chrome's virtual authenticator)
node tests/webpush.mjs                               # Web Push: VAPID-signed, RFC 8291-encrypted, checked by Node's crypto
node tests/gr8run.mjs                                # sessions under gr8: a Gr8Run, stand-ins from gr8s, gr8 copied in by an init container
node tests/attach-busy.mjs                           # a terminal attach waits out an API server busy for a moment, then says why
node tests/usage.mjs                                 # the subscription's 5h/7d usage in the header, from 100 sessions' reports
node tests/logins.mjs                                # log claude in once; later sessions use the stored login and hold no token
node tests/projects.mjs                              # the first session on a repo makes its project and namespace; archive, delete; 100 sessions, 17 projects
node tests/ssh.mjs                                   # SSH servers: set once for every session or some projects; sessions get an sshKey credential, never the key
node tests/images.mjs                                # sessions start from the dialog's image, else the project's default, else the GUI's; the digest is kept
node tests/boot.mjs                                  # a starting session prints its steps as they happen, then gives way to the terminal
node tests/settings.mjs                              # the gear: credentials, logins and passkeys without the palette; fits a phone
node tests/credentials.mjs                           # set a GitHub token in the browser once; it never comes back; sessions get a stand-in
node tests/missions-crd.mjs                          # without the Mission CRD: the dialog says what to install; installed, missions turn on
```

The development toolkit runs this machine's tmux through the image's loader,
so the session image (fedora-toolbox) must have a glibc at least as new.

### Verified, and not yet

Verified on gr8s from inside a gr8 sandbox: sessions on two nodes, terminals
with resize and reattach, stop and start on the same workspace, review and
push errors, hooks and notifications, the queue, schedules and size classes.

Not yet run on a live cluster, because a gr8 sandbox can't create
cluster-scoped objects or build images: fencing (the ClusterNetworkPolicies,
stand-in credentials, approvals and flow history against real gr8s flows), the
admission policy, the AgentSession controller, the images, and a session
surviving a node reboot. The object shapes follow gr8's, and the unit tests
check them.

## License

Apache 2.0.

# multigr8 PRD: a hundred agents, one person

Nov 30, 2026 · @Anthony Green

This document says what multigr8 becomes next, in an order a build loop can follow. It builds on `multigr8 design.md`, whose eight milestones are built. Read that document first: its architecture, isolation rules and gr8s answers still hold. Where the two disagree, this one is newer.

## Contents

- How to work this PRD (for the loop)
- Vision
- Principles
- Users and jobs
- Scale targets
- The model: projects, missions, sessions
- The screen
- Phases 1 to 12
- Non-goals
- Open questions

## How to work this PRD

A loop prompt points here. Each iteration does one unit of work:

1. **Find work.** `bd ready --label prd --exclude-label needs-human`. Take the highest-priority item. Work on it only when everything it depends on is closed.
2. **Break down epics.** If the item is an epic with no open children, read its phase below. Then file its tasks as children (`bd create --parent <epic> --labels prd ...`), each with acceptance criteria, and add the dependencies between them. Then take the first ready task.
3. **Claim.** `bd update <id> --claim`.
4. **Build test-first.** For behaviour, write a failing test before the code: FiveAM in `tests/unit.lisp` or `tests/server.lisp`, and an end-to-end check in `tests/e2e*.mjs` for anything a browser or a Pod does.
5. **Prove it.** Run `make test`. Run the relevant e2e test against a dev GUI (`scripts/dev-serve.sh`, see the README). For a visible change, drive a real browser: headless Chrome over the DevTools protocol works on this machine. Never close a task on "should work".
6. **Close.** `bd close <id> --reason "<what was verified, how>"`. File any follow-up as a new bead with label `prd`.
7. **Commit,** only when the loop prompt grants it: one commit per closed task. The subject states the new behaviour, and the body ends with the Co-Authored-By trailer.
8. **Blocked on a person?** Some things need the operator: cluster-admin installs, real credentials, a node reboot, a decision. Add label `needs-human` and a comment saying exactly what to run or decide. Then take the next ready item. Don't wait.

Rules that hold in every iteration:

- **Never weaken isolation.** See Principles. A change that widens what a session can reach, read or create needs its own bead labelled `needs-human` first.
- **The cluster is the database.** New durable state is a label, an annotation, a custom resource or a claim. It is not a file in the GUI's Pod, except the flow history store, which already exists.
- **Keep the GUI one process.** No new services, queues or databases without a `needs-human` decision.
- **Dependencies:** no build step for the front end. Plain JS modules, served as files. Scripts load from cdn.jsdelivr.net pinned to an exact version, as now.
- **Work in gr8 or gr8s** (the nested checkouts) on a branch named for the bead. Never on their `main`. Those are separate repositories with their own CHANGELOGs and conventions; read their AGENTS.md.
- **Scale is a feature.** Every list, watch and stream added must meet the Scale targets. A test that builds 100 sessions (fake Pods in the store, or the fake API in `tests/server.lisp`) guards each one.

## Vision

One person directs a hundred coding agents the way a lead directs a team. They don't babysit terminals. They set goals, see at a glance who is stuck, answer in a keystroke, compare results, and merge the good work. The agents run on a cluster that never sleeps, each fenced as tightly as a gr8 run on a laptop.

Three things make that possible:

1. **Attention routing.** The screen shows what needs you, not everything that exists. A hundred quiet agents cost nothing. One stuck agent is impossible to miss.
2. **Grouping by intent.** Agents are organised by what they are for (a mission), not by when they started.
3. **Results, not transcripts.** For each agent you see one line saying what it is doing and a diff saying what it did. The terminal is there when you need it.

## Principles

- **Attention is the scarce resource.** Every feature is judged by whether it spends less of the user's attention per agent.
- **Keyboard first, mouse friendly, phone capable.** Every action has a key. The phone layout is an inbox, not a shrunken desktop.
- **Real terminals stay real.** multigr8 never wraps or rewrites the agent's interface. Everything else (summaries, timelines, previews) is read from the side.
- **Fenced by default, the same as gr8.** A session gets gr8's controls, enforced by gr8s and by gr8 itself as the Pod's first process (Phase 7). No session holds a real secret or cluster credentials. No session can widen its own policy.
- **Calm.** No animation for its own sake. Colour carries state and nothing else. The design is quiet so that the one red tile is loud.

## Users and jobs

One user: the owner of the cluster. Teams stay a non-goal.

| Job | Today | Wanted |
| --- | --- | --- |
| Start 20 agents on 20 issues | 20 forms | One mission from a list of issues, in one action |
| See who needs me | Scan the rail | One inbox, oldest wait first, answer inline |
| Know what an agent is doing | Open its terminal | One live line under its name |
| Try three approaches | Three sessions, compared by hand | Best-of-N: one prompt, N agents, diffs side by side |
| Merge the work | Push, open a PR by hand | Review queue: diff, checks, PR, merge |
| Keep cost in check | No idea | Spend per agent and mission, with caps |
| Run nightly chores | Remember to | Scheduled missions |

## Scale targets

These are acceptance criteria for every phase.

| Measure | Target |
| --- | --- |
| Sessions running at once | 100, on one GUI |
| Sessions known (running, stopped, finished) | 1,000 |
| Rail render, 1,000 sessions | under 16 ms per update, virtualised |
| State change to screen | under 2 s, from the Pod watch or a hook |
| Open any session's terminal | under 1 s to first paint |
| Open WebSocket terminals | only the ones on screen, plus at most 4 warm |
| GUI memory with 100 running | under 512 MiB RSS |
| API load at steady state | watches only, no per-session polling |
| Thumbnails (Phase 3) | pushed from the Pod, at most 1 per second per session, 20 per second overall |

## The model: projects, missions, sessions

Three nouns. The model must stay this small.

- **Project.** A repository, or a named piece of work without one. The first session on a repository creates its project; "New project" makes one without. It carries defaults: agent, size, hosts, image, setup script, a template for branch names. Since Phase 11 a project owns a gr8s namespace of its own, a ServiceAccount every session of the project acts as there, and an image catalog; its sessions still run in the GUI's sessions namespace, never in the project's.
- **Mission.** A goal with agents working on it: "Upgrade every service to Go 1.27", "Fix the flaky tests", "Three takes on the new onboarding". A mission has a brief, a project or several, a budget, and a strategy:
  - *Parallel:* one session per item (issues, files, services).
  - *Best-of-N:* the same brief to N sessions, then compare.
  - *Pipeline:* sessions that start when others finish (plan, then build, then review).
  - *Solo:* one session. Every session without a mission is in a mission of one; the UI just doesn't say so.
- **Session.** As now: a Pod and a claim, one agent, one terminal.

Missions are a custom resource, `Mission` (`multigr8.gr8s.io/v1alpha1`), beside `AgentSession`. A session names its mission in a label, `multigr8.gr8s.io/mission`. Tags are free-form, held in an annotation, `multigr8.gr8s.io/tags`. Pins and the user's view settings are UI state: browser storage, which may be lost.

## The screen

```
┌──────────────────────────────────────────────────────────────────────────────────────────┐
│ multigr8   ⌘K Search or act…                      ● 87 running  ◐ 4 need you  $41 today │
├──────────────────────┬───────────────────────────────────────────────────────────────────┤
│ ▸ Inbox           4  │  Mission: Fix the flaky tests          12 agents · 7 done · $9.20│
│ ▸ Review          9  │  ┌────────────┐┌────────────┐┌────────────┐┌────────────┐          │
│ ─ Views ──────────── │  │▓ raft-elec ││ wal-replay ││ snapshot-… ││ watch-cach │          │
│   Running        87  │  │ running    ││ needs you  ││ finished   ││ running    │          │
│   Stuck           2  │  │ "bisecting ││ "Allow pyp ││ +42 −7     ││ "re-runnin │          │
│   Finished       31  │  │  test 14/20"││  i.org?"   ││ ✓ checks   ││  suite x50"│          │
│   Failed          1  │  └────────────┘└────────────┘└────────────┘└────────────┘          │
│ ─ Missions ───────── │  … 8 more tiles                                                  │
│ ◉ Flaky tests   12   │                                                                   │
│ ◉ Go 1.27       40   │  ┌ wal-replay ─────────────────────────────────── needs you ┐    │
│ ◉ Onboarding ×3  3   │  │ Allow pypi.org?  [Once] [Always] [Refuse]                │    │
│ ○ Nightly deps   –   │  │ "I need hypothesis to fuzz the replay path"              │    │
│ ─ Projects ───────── │  │ Reply: ▏                                         [Send]  │    │
│   gr8s           52  │  └──────────────────────────────────────────────────────────┘    │
│   gr8            18  │                                                                   │
│   multigr8       17  │                                                                   │
│ ─ Pinned ─────────── │                                                                   │
│   ★ raft-elec        │                                                                   │
└──────────────────────┴───────────────────────────────────────────────────────────────────┘
```

**The left sidebar** is a navigator, not a session list. Its sections, top to bottom:

1. **Inbox:** sessions that need you. Sorted by how long they have waited.
2. **Review:** finished sessions with a diff not yet merged or discarded.
3. **Views:** saved filters (Running, Stuck, Finished, Failed, plus the user's own).
4. **Missions:** each with a count and a state glyph. Expand one to list its sessions.
5. **Projects:** each with a count.
6. **Pinned.**

Every section collapses. Each count is live. Selecting an entry fills the main area.

**The main area** shows what is selected:

- **The wall:** tiles for a mission, view or project. A tile shows the session's state, its live line (Phase 3), a thumbnail on hover, and its diff size and check status once finished. With 100 tiles the wall is still readable, because colour is state and the tiles are small.
- **Panes:** the terminals, as now (1, 2 or 4).
- **The inbox flow:** one card at a time, keyboard driven.

**The command palette** (Ctrl+K) jumps to anything and does anything: "stop all in Go 1.27", "new mission from issues labelled flaky", "open raft-elec".

## Phases

Each phase is an epic labelled `prd`. Each one ships something usable on its own. Phases 1 to 4 make 100 agents manageable. Phases 5 to 10 make them powerful. Acceptance criteria are what must be shown, not hoped.

### Phase 1. Scale foundation

The GUI holds 1,000 sessions and 100 running without strain.

- One shared watch per resource kind feeds an in-memory index, and the browser gets deltas over one event stream. No per-session polling.
- Terminals attach on demand: when a pane opens. A pane scrolled away keeps its socket warm for 60 s. At most 4 stay warm.
- The rail is virtualised and renders only what is visible.
- A load harness: `tests/scale.mjs` creates N fake sessions through the fake API (or `bash` sessions on a real cluster with `--real`). It measures render time, event lag and GUI RSS against the Scale targets.

Acceptance:
- **Load harness:** at N=1,000 it reports every target met.
- **Real cluster:** 100 real `bash` sessions run on the dev cluster for 30 minutes with no missed state change.

### Phase 2. Navigator and missions

The left sidebar as drawn, and the `Mission` resource.

- **`Mission` CRD:** with a manifest and a controller loop in the GUI. Spec: brief, projects, strategy, budget, item list. Status: counts per state, spend.
- **Sidebar sections:** Inbox, Review, Views, Missions, Projects, Pinned. All collapsible, with live counts.
- **Tags and saved views:** a view is a filter expression over state, mission, project, tag, agent and age. Views live in browser storage.
- **The wall,** for any selection.
- **New mission:**
  - a brief;
  - a strategy;
  - items, given one of three ways: pasted lines, a GitHub issue query, or a beads query (`bd list --json` from a repo);
  - agent, size and hosts.

  The wizard previews the sessions it will make before creating any.

Acceptance:
- **New mission:** a mission of 20 items makes 20 sessions in one action.
- **Grouping:** the sidebar groups them, and the counts follow state changes within 2 s.

### Phase 3. Know what every agent is doing

- **Live line:** a one-line "doing now" for each session, under 80 characters.
  - Source, best first: the agent's own hooks (Claude Code's `PreToolUse` and `PostToolUse` give the tool and its target), then the terminal's last meaningful line.
  - Optionally, a summary of the session's recent screen by a small model (`claude-haiku-5-5`), called by the GUI with the operator's key. This is off by default, at most one call per session per minute, and only while the session is visible or in the inbox.
- **Thumbnails:** the session's first process (`multigr8-session` now, gr8 after Phase 7) posts a screen snapshot (the text grid with colours, not an image) to the hook endpoint when the screen changes. At most once a second. The GUI keeps only the latest snapshot. Tiles render it as text.
- **Timeline:** per session, one time-ordered list:
  - hook events,
  - tool calls,
  - commits,
  - approvals,
  - network flows,
  - state changes.

  It opens beside the terminal.
- **Stuck detection:** a running session with no screen change and no tool call for a set time (default 10 minutes) moves to Stuck. A session whose last lines repeat (a loop) also moves to Stuck.

Acceptance:
- **Live line:** with 100 running sessions, every tile shows a line that matches what its terminal shows, checked on 10 sampled sessions.
- **Stuck:** a session made to hang appears under Stuck within the threshold.

### Phase 4. The inbox and acting in bulk

- **Inbox flow:** each card shows why the session needs you:
  - an approval (Once, Always, Refuse);
  - a question (the agent's last message, a reply box that types into the terminal and presses Enter);
  - a failure (logs, Restart);
  - stuck (the screen, Nudge, Restart, Stop).

  Keys: `j`/`k` move, `a` allows, `r` replies, `o` opens the terminal, `s` skips, `x` stops.
- **Bulk actions:** select across the wall or rail (shift-click, `x` to mark, or "select all in view"). Then Stop, Start, Restart, Delete, Tag, Move to mission, or Broadcast. Broadcast types the same message into every selected agent. It shows a confirmation with the count before anything happens.
- **Command palette:** fuzzy search over sessions, missions, projects, views and actions.
- **Phone:** an inbox-first layout below 700 px. The push notification for Needs you carries Allow and Refuse for approvals (Web Push actions, bead `multigr8-5r0`).

Acceptance:
- **Inbox by keyboard:** clearing an inbox of 10 mixed cards takes only the keyboard, and each action takes effect in the session.
- **Broadcast:** a broadcast to 50 sessions reaches all 50.

### Phase 5. Results: review, compare, merge

- **Review queue:** finished sessions with their diff. For each one:
  - its checks: CI status, polled from GitHub for the pushed branch; any `.multigr8/check` script in the repo, run in the Pod; or both;
  - a one-paragraph summary of the change (by the small model, optional);
  - the actions Push, Open PR, Merge (when allowed and checks pass), Discard, Send back with notes.

  Send back types the notes into the agent and returns the session to Working.
- **Best-of-N compare:** the N diffs side by side, with size, checks, files touched, and time and cost. Pick one to keep. The rest are discarded, and their claims are deleted after a grace period.
- **Overlap radar:** before you merge, warn when two sessions in flight touch the same files. Show the pair, and offer to send one the other's diff.
- **PRs:** created with the operator's GitHub credentials, held by the GUI the way model credentials are now. The session never holds them.

Acceptance:
- **Best-of-N:** a best-of-3 mission ends with one PR opened from the chosen session, and the other two discarded.
- **Overlap radar:** two sessions editing the same file are flagged before either is merged.

### Phase 6. Orchestration: pipelines, schedules, backlog

- **Pipelines:** a mission's sessions can depend on each other. A plan session's output (a file it writes, `.multigr8/plan.md`, or its final message) becomes the next sessions' prompt. Fan-out from a plan: the plan lists items, one per line in a fenced block, and the mission makes one session per item.
- **Schedules:** a mission can run on a cron schedule (nightly dependency bumps, weekly flaky-test hunts). Runs appear as dated children.
- **Backlog feeding:** a mission can follow a query (GitHub issues with a label, or ready beads in a repo). It keeps up to K sessions working through it, starting the next item as one finishes. Items that fail twice are parked for review.
- **Priorities and the queue:** the existing queue (`MULTIGR8_MAX_RUNNING`) gains per-mission priority and per-mission caps. A high-priority mission can pause (Stop, keeping the claim) the lowest-priority running sessions.
- **Agents that ask for help.** Optional and off by default, because it widens what a session can do. A session may ask the GUI, through the hook endpoint, to start a sub-session in its own mission with a brief. The request goes to the inbox for approval unless the mission allows it, up to a cap. This needs a `needs-human` decision before it is built.

Acceptance:
- **Pipeline:** a plan-then-build pipeline runs unattended from one brief to N finished sessions.
- **Backlog:** a mission following a beads query keeps exactly K working until the query is empty.

### Phase 7. gr8 as the session's first process

Bead `multigr8-1u0`. Session Pods get every control a laptop gr8 run gets, from one implementation.

- **In gr8s:** a run object that gr8s turns into the policy objects, replacing both gr8's Go compiler and multigr8's Lisp copy in `src/egress.lisp`. gr8 and multigr8 each just create the run object.
- **In gr8:** a Pod mode (`gr8 --in-pod -- AGENT ...`). It creates no Pod and runs the agent here. It applies Landlock, writes the agent's context, reports refusals in the terminal, collects zombies as PID 1, and posts hook states, live lines and thumbnails for Phase 3.
- **Injection:** gr8 is released as a minimal image holding the static binary. The session Pod mounts it read-only as an image volume, pinned by digest, at `/opt/gr8`, and runs `/opt/gr8/gr8` first. Any image is then a session image. Clusters without image volumes fall back to an init container copying gr8 into an empty volume.
- Session Pods carry the gr8 sandbox labels (`gr8s.io/gr8-command` and the rest), so gr8s treats them exactly as a gr8 run.

Acceptance:
- **Same verdicts:** a session started on `fedora-toolbox` with no agent image shows gr8's controls. In `tests/e2e-fenced.mjs`, a refused host is explained in the terminal, a write outside the workspace is denied by Landlock, and the egress verdicts match a laptop gr8 run of the same policy.
- **One compiler:** `src/egress.lisp` no longer builds policy objects.

### Phase 8. Previews

- **Preview URLs:** a session that serves something gets a URL through the cluster's Gateway, `NAME.<namespace>.<domain>`. This builds on bead `multigr8-boe` (gr8s's route permission and hostname rule, and gr8's `--route`). The tile shows a Preview button. The GUI proxies authentication, so previews are behind the same login.
- **Port detection:** when a session starts listening on a port, the timeline says so and offers a preview.
- **Screenshots:** for a web preview, the review card can show a screenshot taken by headless Chrome in a separate Pod.

Acceptance:
- **Preview:** a session running `python3 -m http.server` gets a working preview URL, reachable only after login.

### Phase 9. Cost, capacity and health

- **Spend:** tokens and estimated dollars per session, mission and day.
  - Source, best first: the agent's own usage reports, through hooks or a status line; then counts of model-API requests from gr8s flow records.
  - Every estimate is labelled as one.
- **Usage ceilings** (replacing dollar budgets: agents run on subscriptions): while the subscription's 5-hour usage is at or above the GUI's ceiling, or a mission's lower one, queued sessions wait, saying why, and start when the window resets.
- **Capacity:** nodes, their free CPU and memory, and sessions per node, on one page. The queue starts a session only where it fits. Sizes map to nodes, as now.
- **Health:** the GUI's own page (watch lag, open sockets, memory, hook error rate). Alerts go to the same notification channel.

Acceptance:
- **Spend:** a mission's spend matches the sum of its sessions' spend.
- **Usage ceilings:** a session queued above the ceiling starts within seconds of the window's reset.

### Phase 10. Memory and craft

- **Templates:** a session or mission saved as a template, with brief, agent, hosts, size, setup and checks. "New from template" is one step.
- **Fork and rewind:** fork a session's claim at its current state into a new session, to try another direction without losing this one. Rewind is a fork from an earlier snapshot. This needs claim snapshots or copies; gr8s local-path can copy a directory.
- **Shared lessons:** a project-level notes file (`.multigr8/lessons.md` in the repo, or a ConfigMap) that every new session in the project is told about. The review step offers to add a lesson from a sent-back session.
- **Search everywhere:** across sessions' timelines, live lines, diffs and final messages.
- **Audit log:** every action the user or the GUI takes on a session, as Kubernetes events on the session's Pod, plus a durable copy in the flow history store.

Acceptance:
- **Fork:** a forked session starts on a copy of the parent's working tree and conversation, and the parent is unchanged.

### Phase 11. Projects own a namespace and images

Agents need somewhere to run what they build against (a database, a service, a container they only have as an image) and a way to keep an environment they set up. Each project gets a gr8s namespace of its own and a catalog of images, and every session starts from an image.

Decided (2026-12-01):
- **Sessions stay** in the GUI's sessions namespace. The project namespace is the agents' to use; a session there could exec into its siblings, delete them, or read the stored logins.
- **One ServiceAccount per project**, which every session of the project acts as in its namespace.
- **Builds by a multigr8 controller**, in the GUI.
- **The registry is zot** (a lab registry), for now.

- **Projects become real:** the first session on a repository creates its project; "New project" makes one without a repository. Each project has a namespace (`mg8-PROJECT`) with Pod Security `baseline` (so KubeVirt VMs run there), a quota, default-deny networking, and a ServiceAccount with namespace-admin rights and KubeVirt VMs, less RBAC and less reading Secrets it didn't make. Archive scales the namespace's workloads to zero and stops the project's sessions; Delete removes the namespace after listing what goes.
- **Agents are told:** the agent's context names its namespace, says `kubectl` works there without `-n`, and says how to build an image. The session reaches the API server as a gr8 run does (`kubernetes.gr8s.internal`), the project's token injected by the egress proxy: the Pod holds no ServiceAccount token.
- **Leftovers:** what an agent creates in the namespace is labelled with its session (an admission rule), so the project page lists workloads whose session has ended, to clean up in one step.
- **Image catalog:** each image has a name, tag and digest; its provenance (the session, Containerfile and commit that built it, its base); an SBOM made at build time and stored beside it in the registry as an OCI referrer; the sessions that run it; and whether it can host a session (a smoke test after each build: it starts, tmux and the agent run). Sessions record the digest they ran.
- **Every session starts from an image:** the New session and New mission dialogs pick one, the project's default first, then the global default (`fedora-toolbox` with the toolkit until an agent image is published). The picker shows a line from each image's SBOM, not just a tag.
- **Agents build images:** `multigr8-image build NAME` in a session (or an `ImageBuild` object the agent creates in its namespace) asks the GUI's controller to build the Containerfile in a disposable builder Pod in the project namespace (rootless, the only place user namespaces are used), make its SBOM, and push both to the project's path in zot with a stand-in credential. New images are drafts; the operator promotes one to the project's default, or to shared.
- **Later in the phase:** "Bake this into an image" from a session (a Containerfile from what its agent installed); suggestions from what sessions keep installing; an SBOM diff between two images, shown when the default changes; rebuild when a base moves.

Acceptance:
- **Namespace:** a new project's sessions can `kubectl run` a database in the project namespace and reach it as `NAME.mg8-PROJECT.svc.cluster.local`, and cannot read the stored logins or touch another project's namespace.
- **Images:** an agent's `multigr8-image build` produces a draft image with an SBOM in zot; once promoted, a new session starts from it and records its digest.
- **No new privileges in sessions:** session Pods stay restricted, non-root, with no ServiceAccount token.

### Phase 12. A mission's whole life

A mission today is created and then only watched: nothing pauses it, approves its plan, notices it is blocked, says it is finished, or cleans it up. On 2026-12-02 a revoked login failed every session of a mission at once, and the mission was left at "0 of 0 done" with no way on. Every control below follows from a mission state.

- **A mission state,** in `status.phase`: Planning, Waiting for approval, Running, Paused, Blocked, Finished, Archived. The controller sets it from the spec and its sessions; the sidebar glyph, the inbox and the summary's buttons follow it. `status.counts` holds only the states its sessions are in now.
- **Pause, Continue, Stop:** Pause starts nothing new (queued sessions wait, running ones go on); Stop stops every session, keeping workspaces, and makes no more; Continue undoes either.
- **Approve the plan:** a pipeline's plan waits in Waiting for approval: the summary shows its items, editable, with Approve, Re-plan (a new plan session, told what was wrong) and Discard. Nothing fans out before Approve. A mission may opt out (`spec.autoApprove`).
- **Blocked:** when several of a mission's sessions fail for one cause (the agent's login, the usage ceiling, gr8s refusing its Gr8Run), the mission goes to Blocked with that cause and starts nothing more; Continue retries once the cause is fixed. The inbox shows one row for the mission, not one per session.
- **Recover:** per item, Retry (a new session beside the failed workspace, told about it) and Skip; for the mission, Retry failed, and Resume (make again the sessions it asks for that are gone). `status.made` stops blocking them.
- **Finished:** a mission is Finished when every item is done, skipped or parked; its summary says what succeeded, what failed and what waits for review, and its review queue lists its sessions' results to push or open PRs for in one step. Best-of-N keeps Compare and Keep.
- **Archive and Delete:** Archive moves a finished mission out of the sidebar into an Archived view, its record kept; Delete says what goes (its sessions and workspaces, or keep them as plain sessions) and removes it.
- **Again:** Run again (a new mission from the same spec), Run again with the failed items only, and Duplicate (the New mission dialog filled in). A scheduled mission gains Run now, Skip next run and Pause schedule.
- **Edit while running:** concurrency, priority, usage ceiling and schedule; add and remove items; change the brief for items not yet started.

Acceptance:
- **States:** each of the seven states is reached by a test, and the sidebar and summary show it with only the controls that apply.
- **Approval:** a pipeline makes no step sessions until Approve; an edited plan's items are the ones made.
- **Blocked:** three sessions failing with "OAuth token revoked" block their mission after the third; no fourth starts.
- **Resume:** a mission whose session was deleted makes it again on Resume, and only that one.
- **Scale:** a 100-item mission's summary, state and counts stay within the Scale targets.

## Also in scope

Smaller items that ride along, filed as their own beads:

- **Badge after the agent exits** (bug `multigr8-3b5`): a session whose agent has exited shows Finished or Failed, never Working.
- **Codex in dev sessions:** an install path, like the one Claude Code has.
- **Passkey login** (`multigr8-uss`), **Web Push** (`multigr8-5r0`), **Codex shared login** (`multigr8-vop`).

## Non-goals

- **Teams.** Multiple users, roles and shared sessions. One user still.
- **An editor in the browser.** Diffs and terminals only.
- **Agent-specific UIs.** No re-rendering of Claude Code or Codex output. Live lines and timelines are read from the side.
- **A hosted service.** multigr8 runs on the user's cluster.

## Open questions

Decisions for the operator. Each blocks only the item named.

- [ ] Phase 3: may the GUI send screen text to a model API for summaries? Default no.
- [ ] Phase 5: which GitHub credential, and which merge strategy? Default: a fine-grained token in the credentials Secret, and squash.
- [ ] Phase 6: may agents start sub-sessions, and under what cap?
- [ ] Phase 7: where gr8's run object lives in gr8s, and its API shape.
- [ ] Phase 8: the Gateway, its domain, and the private network it listens on.

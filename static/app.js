// multigr8 in the browser: the session rail, terminal panes, and the dialogs
// for new sessions, review and network history. The page holds no state the
// server doesn't: it follows /api/events, and a terminal is a WebSocket to
// tmux in the session's Pod.
"use strict";

const $ = (selector, root = document) => root.querySelector(selector);
const stateLabels = {
  queued: "Queued", starting: "Starting", working: "Working", idle: "Idle", "needs-you": "Needs you",
  finished: "Finished", stopped: "Stopped", failed: "Failed", stuck: "Stuck",
};

// A session's workspace and its agent, told apart (multigr8-dmy.1): while the workspace
// is online the badge says what the agent is doing, else where the workspace is.
const agentStateLabels = {working: "Working", idle: "Idle", awaiting: "Awaiting you", blocked: "Blocked",
                          exited: "Exited", unknown: "Unknown"};
const agentStateWhy = {
  working: "it reported working, or its terminal just had output", idle: "its turn is done, or its shell is at its prompt",
  awaiting: "it waits on your approval or answer", blocked: "its screen has stopped changing, or loops",
  exited: "the agent exited; the workspace is still open", unknown: "it has reported nothing, and its terminal is quiet",
};
const workspaceStateLabels = {queued: "Queued", starting: "Starting", online: "Online", stopping: "Stopping",
                              stopped: "Stopped", failed: "Failed", unknown: "Unknown"};
const agentStateClass = {working: "working", idle: "idle", awaiting: "needs-you", blocked: "stuck",
                         exited: "failed", unknown: "unknown"};
function stateBadge(s) {
  if (!s.workspaceState) return el("span", {class: `badge ${s.state}`}, stateLabels[s.state] || s.state);
  const workspace = workspaceStateLabels[s.workspaceState] || s.workspaceState;
  if (s.agentState) {
    return el("span", {class: `badge ${agentStateClass[s.agentState] || s.agentState}`, "data-agent-state": s.agentState,
                       title: `Workspace ${workspace.toLowerCase()} · agent ${agentStateLabels[s.agentState].toLowerCase()}: ${agentStateWhy[s.agentState]}`},
              agentStateLabels[s.agentState] || s.agentState);
  }
  // Its cluster can't be reached: nothing is known of it (multigr8-j31).
  const why = s.clusterFailure ? `: cluster ${s.cluster} can't be reached (${s.clusterFailure})` : "";
  return el("span", {class: `badge ${s.workspaceState}`, "data-workspace-state": s.workspaceState, title: `Workspace ${workspace.toLowerCase()}${why}`},
            workspace);
}

const app = {
  sessions: new Map(),   // name -> session JSON
  missions: new Map(),   // name -> mission JSON
  projects: new Map(),   // name -> project JSON (multigr8-kdw.1)
  selection: {kind: "view", key: "all"},  // what the list shows; see selectionTest
  pins: new Set(),       // pinned session names (this browser's)
  savedViews: [],        // [{name, query}] (this browser's); see viewTest
  marked: new Set(),     // sessions marked for a bulk action
  collapsed: new Set(),  // collapsed navigator sections (this browser's)
  showArchived: false,   // archived missions listed in the navigator
  panes: [],             // [{name, element, term, fit, socket, ...}] in pane order
  focused: 0,
  layout: 1,
  config: null,
  ctrl: false,
  view: "wall",          // the main area: "wall" or "panes"
  loaded: false,         // the event stream's first sessions snapshot has landed (multigr8-154)
  connection: "connecting",  // "connecting", "live" or "reconnecting"
};

// ---------------------------------------------------------------- utilities

async function api(method, path, body) {
  const response = await fetch(path, {
    method,
    headers: body ? {"Content-Type": "application/json"} : {},
    body: body ? JSON.stringify(body) : undefined,
    credentials: "same-origin",
  });
  if (response.status === 401) { location.href = "/static/login.html"; throw new Error("log in"); }
  const text = await response.text();
  const data = text ? JSON.parse(text) : null;
  if (!response.ok) throw new Error((data && data.error) || response.statusText);
  return data;
}

// A toast may offer one action, a button, and stays a little longer for it.
function toast(message, kind = "info", action = null) {
  const element = document.createElement("div");
  element.className = `toast ${kind}`;
  element.textContent = message;
  if (action) {
    const button = document.createElement("button");
    button.textContent = action.label;
    button.dataset.toastAction = action.label;
    button.addEventListener("click", () => { element.remove(); action.run(); });
    element.append(" ", button);
  }
  $("#toasts").append(element);
  setTimeout(() => element.remove(), action ? 15000 : 6000);
}

// A session's notice: its title on one line, the agent's words on hover only;
// none for a session already in front of you.
function sessionNotice(note) {
  if (note.name && !document.hidden && app.view === "panes" && app.panes.some((pane) => pane.name === note.name)) return;
  const element = el("button", {class: `toast notice ${note.state === "finished" ? "info" : "attention"}`,
                                title: `${note.title}\n\n${note.body}`}, note.title);
  element.addEventListener("click", () => { element.remove(); note.name ? openInPane(note.name) : showHealth(); });
  $("#toasts").append(element);
  setTimeout(() => element.remove(), 6000);
}

function el(tag, attributes = {}, ...children) {
  const element = document.createElement(tag);
  for (const [key, value] of Object.entries(attributes)) {
    if (key === "class") element.className = value;
    else if (key.startsWith("on")) element.addEventListener(key.slice(2), value);
    else element.setAttribute(key, value);
  }
  for (const child of children) element.append(child);
  return element;
}

// A session's name for people (multigr8-a6s): its title, else what it was asked
// to do, its branch, its agent and project, or when it started; the generated
// name only when nothing else is known.
const agentNames = {claude: "Claude", codex: "Codex", bash: "Bash shell"};
function titleOf(session) {
  if (session.title || session.brief || session.branch) return session.title || session.brief || session.branch;
  const agent = agentNames[session.agent] || session.agent;
  if (agent && (session.projectName || session.project)) return `${agent} in ${session.projectName || session.project}`;
  const started = session.created ? new Date(session.created) : null;
  if (agent && started && !isNaN(started)) {
    const today = started.toDateString() === new Date().toDateString();
    const when = started.toLocaleString([], today ? {hour: "2-digit", minute: "2-digit"}
                                                  : {month: "short", day: "numeric", hour: "2-digit", minute: "2-digit"});
    return `${agent}, started ${when}`;
  }
  return session.name;
}

// ---------------------------------------------------------------- the rail

// The wall shows what the navigator chose as tiles, in as many columns as fit, and
// draws only the tiles in view, so a thousand sessions cost what a screenful does. A
// tile is rebuilt only when what it shows changes. Events mark it stale, and it
// renders once per frame.
const TILE_W = 280, TILE_GAP = 8, TILE_ROW = 96 + TILE_GAP;
const TABLE_ROW = 52;   // a row of the Overview's table (multigr8-dmy.5)
const rail = {order: null, rows: new Map(), frame: 0};

function railOrder() {
  const test = selectionTest(app.selection);
  // In a mission, its tiles are its one list of items, blocked work first
  // (multigr8-dmy.2); the order is taken when the view is, so tiles don't jump.
  const rank = app.selection.kind === "mission" ? (s) => missionGroupOrder.indexOf(missionGroupOf(s)) : () => 0;
  rail.order ||= [...app.sessions.values()]
    .filter(test)
    .sort((a, b) => rank(a) - rank(b) || (b.created || "").localeCompare(a.created || ""))
    .map((session) => session.name);
  return rail.order;
}

// ---------------------------------------------------------------- the palette

// Ctrl+K (multigr8-eco.4): every session, mission, project and view, and what can be
// done, found by the letters of a few words in order; Enter goes or does.
const palette = {items: [], shown: [], at: 0};

// Templates (multigr8-uuz.1): the selected mission, or the focused pane's session,
// saved to make again; each template a one-step "New from" in the palette.
let templates = [];
const loadTemplates = () => api("GET", "/api/templates").then((list) => { templates = list; }).catch(() => {});

// Logging in once (multigr8-dfw): an agent's login, saved from a session started for
// it, which every later session shares through gr8s.
let logins = [];
const loadLogins = () => api("GET", "/api/logins").then((list) => { logins = list; }).catch(() => {});

async function startLogin(agent, cluster) {
  try {
    const {session} = await api("POST", `/api/logins/${encodeURIComponent(agent)}/start`, cluster ? {cluster} : undefined);
    toast(`Log ${agent} in, in ${session}: multigr8 keeps the login for every session once it's there`);
    showView("panes"); openInPane(session);
  } catch (error) { toast(error.message, "error"); }
}

async function saveLogin(session, agent = app.sessions.get(session)?.login) {
  try {
    await api("POST", `/api/logins/${encodeURIComponent(agent)}/save`, {session});
    toast(`Saved ${agent}'s login: new sessions use it, and gr8s refreshes it for all of them`, "info",
          {label: "Delete the login session", run: () => api("DELETE", `/api/sessions/${encodeURIComponent(session)}`)});
    loadLogins();
  } catch (error) { toast(error.message, "error"); }
}

async function forgetLogin(agent) {
  try {
    await api("DELETE", `/api/logins/${encodeURIComponent(agent)}`);
    toast(`Forgot ${agent}'s stored login: new sessions log in for themselves`);
    loadLogins();
  } catch (error) { toast(error.message, "error"); }
}

// What is in front of you: the focused pane's session when panes show, else the
// selected mission's wall.
function templateSource() {
  const pane = app.view === "panes" ? app.panes[app.focused] : null;
  if (pane?.name) return {kind: "session", from: pane.name};
  if (app.selection.kind === "mission" && app.missions.has(app.selection.key)) return {kind: "mission", from: app.selection.key};
  return null;
}

async function saveTemplate() {
  const source = templateSource();
  if (!source) { toast("Select a mission, or focus a session's pane, to save it as a template", "error"); return; }
  const suggested = source.kind === "mission" ? source.from.replace(/-[a-z0-9]{5}$/, "") : titleOf(app.sessions.get(source.from));
  const name = prompt(`Save this ${source.kind} as a template named`, suggested);
  if (!name) return;
  try {
    await api("POST", "/api/templates", {name, ...source});
    await loadTemplates();
    toast(`Saved the template ${name}`);
  } catch (error) { toast(error.message, "error"); }
}

// Fork (multigr8-uuz.5): a new session on a copy of this one's tree and conversation.
async function forkSession(name) {
  try {
    const {name: fork} = await api("POST", `/api/sessions/${encodeURIComponent(name)}/fork`);
    toast(`Forking ${titleOf(app.sessions.get(name))} into ${fork}: it starts once its copy is made`);
  } catch (error) { toast(error.message, "error"); }
}

// Rewind (multigr8-uuz.6): a fork as the session was at one of its snapshots.
async function rewindSession(name, snapshot) {
  if (!snapshot) {
    let snapshots;
    try { snapshots = await api("GET", `/api/sessions/${encodeURIComponent(name)}/snapshots`); } catch (error) { toast(error.message, "error"); return; }
    if (!snapshots.length) { toast("No snapshots yet: one is taken each time the agent finishes a turn", "error"); return; }
    const answer = prompt(`Rewind to which snapshot? (UTC)\n${snapshots.map((s, i) => `${i + 1}. ${s}`).join("\n")}`, String(snapshots.length));
    snapshot = snapshots[Number(answer) - 1];
    if (!snapshot) return;
  }
  try {
    const {name: fork} = await api("POST", `/api/sessions/${encodeURIComponent(name)}/rewind`, {snapshot});
    toast(`Rewinding ${titleOf(app.sessions.get(name))} to ${snapshot} in ${fork}; it starts once its copy is made`);
  } catch (error) { toast(error.message, "error"); }
}

// Web Push (multigr8-5r0): with the page closed, the browser's push service brings
// the GUI's notifications; the service worker shows them.
async function subscribePush() {
  if (!("serviceWorker" in navigator) || !("PushManager" in window)) return false;
  try {
    const registration = await navigator.serviceWorker.register("/sw.js");
    await navigator.serviceWorker.ready;
    const {publicKey} = await api("GET", "/api/push/key");
    const subscription = await registration.pushManager.getSubscription()
      || await registration.pushManager.subscribe({userVisibleOnly: true, applicationServerKey: b64.decode(publicKey)});
    await api("POST", "/api/push/subscriptions", subscription.toJSON());
    return true;
  } catch (error) {
    console.warn("web push:", error);
    return false;
  }
}

// Passkeys (multigr8-uss): added here, while logged in; used on the login page.
const b64 = {
  decode: (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0)),
  encode: (buffer) => btoa(String.fromCharCode(...new Uint8Array(buffer))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""),
};

async function addPasskey() {
  if (!window.PublicKeyCredential) { toast("This browser has no passkeys", "error"); return; }
  const name = prompt("A name for this passkey (the device it's on):", navigator.platform || "passkey");
  if (name === null) return;
  try {
    const options = await api("POST", "/api/passkeys/options");
    const credential = await navigator.credentials.create({publicKey: {
      ...options, challenge: b64.decode(options.challenge),
      user: {...options.user, id: b64.decode(options.user.id)},
      excludeCredentials: options.excludeCredentials.map((c) => ({...c, id: b64.decode(c.id)})),
    }});
    await api("POST", "/api/passkeys", {name, clientDataJSON: b64.encode(credential.response.clientDataJSON),
                                         attestationObject: b64.encode(credential.response.attestationObject)});
    toast(`Added the passkey ${name}`);
  } catch (error) { toast(`No passkey added: ${error.message}`, "error"); }
}

async function showPasskeys() {
  let passkeys;
  try { passkeys = await api("GET", "/api/passkeys"); } catch (error) { toast(error.message, "error"); return; }
  openDrawer("Passkeys", passkeys.length
    ? el("table", {class: "flows"}, el("tbody", {}, ...passkeys.map((p) => el("tr", {"data-passkey": p.id},
        el("td", {}, p.name), el("td", {}, (p.created || "").slice(0, 10)),
        el("td", {}, el("button", {class: "danger", onclick: async () => {
          if (!confirm(`Remove the passkey ${p.name}?`)) return;
          await api("DELETE", `/api/passkeys/${encodeURIComponent(p.id)}`);
          showPasskeys();
        }}, "Remove"))))))
    : el("p", {class: "muted"}, "No passkeys yet. Add one from the palette: Add a passkey."),
    [el("button", {class: "primary", onclick: addPasskey}, "Add a passkey")]);
}

// Projects (multigr8-kdw.1): each owns a namespace its sessions' agents act in.
let projectList = [];
const loadProjects = () => api("GET", "/api/projects").then((list) => { projectList = list; }).catch(() => {});

// A repository's URL makes the project its sessions go in; a name, one for work
// without a repository (multigr8-43d).
async function newProject() {
  const answer = (prompt("New project: a repository's URL, or a name (lowercase letters, digits and dashes) for work without one") || "").trim();
  if (!answer) return;
  const body = /^[a-z][a-z0-9+.-]*:\/\/|^git@/i.test(answer) ? {repo: answer} : {name: answer, title: answer};
  try {
    const {name} = await api("POST", "/api/projects", body);
    toast(`Made project ${name}: its namespace is mg8-${name}`);
  } catch (error) { toast(error.message, "error"); }
}

async function archiveProject(p, archived) {
  try {
    await api("POST", `/api/projects/${encodeURIComponent(p.name)}/archive`, {archived});
    toast(archived ? `Archived ${p.name}: its sessions stop and its workloads scale to zero` : `${p.name} is active again`);
  } catch (error) { toast(error.message, "error"); }
}

async function deleteProject(p) {
  let contents;
  try { contents = await api("GET", `/api/projects/${encodeURIComponent(p.name)}/contents`); } catch (error) { toast(error.message, "error"); return; }
  const lines = contents.objects.map((o) => `${o.kind}: ${o.names.join(", ")}`);
  if (contents.sessions.length) lines.push(`Sessions (kept, but without the namespace): ${contents.sessions.join(", ")}`);
  if (!confirm(`Delete project ${p.name} and its namespace ${contents.namespace}?\n\n${lines.join("\n") || "It holds nothing."}`)) return;
  try { await api("DELETE", `/api/projects/${encodeURIComponent(p.name)}`); toast(`Deleting ${p.name} and ${contents.namespace}`); }
  catch (error) { toast(error.message, "error"); }
}

// Settings: what is set once and used everywhere, without knowing the palette.
async function showSettings() {
  await loadLogins();
  const section = (title, text, ...actions) => el("section", {class: "settings-section"},
    el("h3", {}, title), el("p", {class: "muted"}, text), el("div", {class: "settings-actions"}, ...actions));
  // Each other cluster keeps its own login, logged in there (multigr8-j31.3).
  const others = (app.config?.clusters || []).filter((c) => !c.home).map((c) => c.name);
  const loginRows = logins.map((l) => el("div", {class: "settings-login", "data-login": l.agent},
    el("span", {}, `${l.agent}: ${l.stored ? "stored, shared by every session" : "not stored"}` +
                   (others.length ? ` · on ${others.map((c) => `${c} ${(l.clusters || []).includes(c) ? "too" : "not yet"}`).join(", ")}` : "")),
    l.available ? el("button", {onclick: () => { $("#drawer").close(); startLogin(l.agent); }}, l.stored ? "Log in again" : "Log in once") : "",
    ...(l.available && l.stored ? others.map((c) => el("button", {onclick: () => { $("#drawer").close(); startLogin(l.agent, c); }}, `Log in on ${c}`)) : []),
    l.stored ? el("button", {class: "danger", onclick: async () => { await forgetLogin(l.agent); showSettings(); }}, "Forget") : ""));
  openDrawer("Settings", [
    section("Credentials", "Tokens and keys sessions use without holding them: GitHub (GH_TOKEN), other git hosts, a Claude subscription token, SSH servers.",
            el("button", {class: "primary", onclick: showCredentials}, "Credentials…")),
    el("section", {class: "settings-section"}, el("h3", {}, "Logins"),
       el("p", {class: "muted"}, logins.some((l) => l.available)
         ? "Log an agent in once; every later session of it starts logged in."
         : "Logging in once needs gr8s egress (MULTIGR8_EGRESS=gr8s)."), ...loginRows),
    section("Network", "Hosts every session may reach without asking, beside its agent's and repository's own.",
            el("button", {onclick: showHosts}, "Network…")),
    section("Passkeys", "Log in to this GUI with a passkey instead of the password.",
            el("button", {onclick: showPasskeys}, "Passkeys…")),
    section("Look", "How this browser shows multigr8: Quiet, or Acme, after Plan 9's editor.",
            ...Object.entries(LOOKS).map(([look, name]) => el("button", {
              "data-look": look, "aria-pressed": String(currentLook() === look),
              onclick: () => { setLook(look); showSettings(); }}, name))),
    el("p", {class: "muted"}, "Everything else is in the command palette: Ctrl+K (⌘K), or the ⌘K button, outside a terminal."),
  ]);
}

// Hosts every session may reach (multigr8-1aj): one a line, kept in the cluster;
// a change reaches running sessions at once. An approval's Allow everywhere adds one.
async function showHosts() {
  let state;
  try { state = await api("GET", "/api/hosts"); } catch (error) { toast(error.message, "error"); return; }
  const list = el("textarea", {name: "hosts", rows: "16", spellcheck: "false", class: "hosts-list",
                               placeholder: "pypi.org\nproxy.golang.org"});
  list.value = state.hosts.join("\n");
  const save = async (event) => {
    event.preventDefault();
    try {
      const saved = await api("PUT", "/api/hosts", {hosts: list.value.split(/\s+/).filter(Boolean)});
      list.value = saved.hosts.join("\n");
      toast(`${saved.hosts.length} hosts allowed for every session`);
    } catch (error) { toast(error.message, "error"); }
  };
  openDrawer("Network", [
    el("p", {class: "muted"}, "Every session may reach these, one a line, without asking; *.example.com is any name under example.com. Anything else waits for your answer. A session's own approvals stay its own."),
    el("form", {class: "hosts-form", onsubmit: save}, list, el("button", {class: "primary"}, "Save")),
  ]);
}

// Credentials (multigr8-k2a): set a token once; it goes into the credentials Secret
// and never comes back to the browser. Sessions get stand-ins for it.
async function showCredentials() {
  let state;
  try { state = await api("GET", "/api/credentials"); } catch (error) { toast(error.message, "error"); return; }
  const kind = el("select", {name: "kind"},
    el("option", {value: "git-github.com"}, "GitHub token (GH_TOKEN)"),
    el("option", {value: "git-"}, "Token for another git host"),
    el("option", {value: "claude-oauth-token"}, "Claude subscription token (claude setup-token)"));
  const host = el("input", {name: "host", placeholder: "git.example.com", hidden: true, autocomplete: "off"});
  const token = el("input", {name: "token", type: "password", placeholder: "paste the token", autocomplete: "off"});
  kind.addEventListener("change", () => { host.hidden = kind.value !== "git-"; });
  const save = async (event) => {
    event.preventDefault();
    const key = kind.value === "git-" ? `git-${host.value.trim().toLowerCase()}` : kind.value;
    try {
      await api("PUT", `/api/credentials/${encodeURIComponent(key)}`, {token: token.value.trim()});
      token.value = "";
      toast(`Set ${key}: new sessions get a stand-in for it`);
      showCredentials();
    } catch (error) { toast(error.message, "error"); }
  };
  const rows = state.credentials.filter((c) => !c.ssh).map((c) => el("tr", {"data-credential": c.key},
    el("td", {}, c.label), el("td", {class: "muted"}, (c.hosts || []).join(", ") || c.key),
    el("td", {class: "muted"}, c.ignored ? "ignored: subscriptions only" : (c.setAt || "").slice(0, 10)),
    el("td", {}, c.ignored ? "" : el("button", {class: "danger", onclick: async () => {
      if (!confirm(`Remove ${c.label}? New sessions won't get it.`)) return;
      try { await api("DELETE", `/api/credentials/${encodeURIComponent(c.key)}`); showCredentials(); }
      catch (error) { toast(error.message, "error"); }
    }}, "Remove"))));
  openDrawer("Credentials", [
    el("p", {class: "muted"}, state.brokered
      ? "Sessions never hold these: each gets a stand-in, which gr8s swaps for the real token on the right hosts. A GitHub token reaches the session's own repository over git and REST, and GitHub's GraphQL API, where only the token's own scope limits it: use a fine-grained token for just the repositories agents work on."
      : "Sessions get these only with gr8s egress (MULTIGR8_EGRESS=gr8s), as stand-ins; this GUI runs without it."),
    rows.length ? el("table", {class: "flows"}, el("tbody", {}, ...rows)) : el("p", {class: "muted"}, "None set yet."),
    el("form", {class: "credential-form", onsubmit: save}, kind, host, token, el("button", {class: "primary"}, "Save")),
    ...sshServersSection(state),
    el("p", {class: "muted"}, `Kept in the Secret ${state.secret}.`),
  ]);
}

// SSH servers: agents run ssh HOST COMMAND, and gr8s's bastion logs in with a key
// they never hold, once the server's host key is the one given here. Each is for
// every session, or for the sessions of the projects chosen.
function sshServersSection(state) {
  const servers = state.credentials.filter((c) => c.ssh);
  const field = (name, attributes) => el("input", {name, autocomplete: "off", spellcheck: "false", ...attributes});
  const host = field("ssh-host", {placeholder: "build.example.com"});
  const port = field("ssh-port", {placeholder: "22", inputmode: "numeric", class: "ssh-port"});
  const user = field("ssh-user", {placeholder: "user to log in as (optional)"});
  const key = el("textarea", {name: "ssh-key", rows: "5", spellcheck: "false", autocomplete: "off",
                              placeholder: "-----BEGIN OPENSSH PRIVATE KEY-----\n… a key made for this alone, with no passphrase"});
  const known = el("textarea", {name: "ssh-known-hosts", rows: "3", spellcheck: "false",
                                placeholder: "build.example.com ssh-ed25519 AAAA…"});
  const everyone = el("input", {type: "radio", name: "ssh-scope", value: "all", checked: true});
  const some = el("input", {type: "radio", name: "ssh-scope", value: "projects"});
  // Live from the event stream, a project with no sessions yet too; one an edited
  // server names stays offered even while it is being deleted.
  const projects = [...app.projects.values()].filter((p) => !p.deleting)
    .sort((a, b) => a.name.localeCompare(b.name));
  const boxes = projects.map((p) => el("label", {class: "ssh-project"},
    el("input", {type: "checkbox", name: "ssh-project", value: p.name}), " ", p.title || p.name));
  const choices = el("div", {class: "ssh-projects", hidden: true},
    ...(boxes.length ? boxes : [el("span", {class: "muted"}, "No projects yet: make one with New project…")]));
  const scope = () => { choices.hidden = !some.checked; };
  everyone.addEventListener("change", scope);
  some.addEventListener("change", scope);
  let editing = null;
  const edit = (server) => {
    editing = server.host;
    host.value = server.host; host.readOnly = true;
    port.value = server.port === 22 ? "" : String(server.port);
    user.value = server.user || "";
    known.value = server.knownHosts;
    key.value = "";
    key.placeholder = "the key set already is kept; paste one to replace it";
    some.checked = !!server.projects; everyone.checked = !server.projects;
    for (const box of choices.querySelectorAll("input")) box.checked = (server.projects || []).includes(box.value);
    scope();
    host.scrollIntoView({block: "center"});
  };
  const save = async (event) => {
    event.preventDefault();
    const name = host.value.trim().toLowerCase();
    const chosen = [...choices.querySelectorAll("input:checked")].map((box) => box.value);
    if (some.checked && !chosen.length) { toast("Choose a project, or every session", "error"); return; }
    try {
      await api("PUT", `/api/ssh/${encodeURIComponent(name)}`, {
        key: key.value, knownHosts: known.value, user: user.value.trim(),
        port: port.value.trim() || 22, projects: some.checked ? chosen : null});
      toast(`${editing ? "Changed" : "Set"} SSH to ${name}: new sessions ${some.checked ? `of ${chosen.join(", ")} ` : ""}get it`);
      showCredentials();
    } catch (error) { toast(error.message, "error"); }
  };
  const rows = servers.map((c) => el("tr", {"data-credential": c.key},
    el("td", {}, `${c.ssh.user ? `${c.ssh.user}@` : ""}${c.ssh.host}${c.ssh.port === 22 ? "" : `:${c.ssh.port}`}`),
    el("td", {class: "muted"}, c.ssh.projects ? `projects ${c.ssh.projects.join(", ")}` : "every session"),
    el("td", {class: "muted"}, (c.setAt || "").slice(0, 10)),
    el("td", {}, el("button", {onclick: () => edit(c.ssh)}, "Edit"),
       el("button", {class: "danger", onclick: async () => {
         if (!confirm(`Remove SSH to ${c.ssh.host}? New sessions won't get it.`)) return;
         try { await api("DELETE", `/api/credentials/${encodeURIComponent(c.key)}`); showCredentials(); }
         catch (error) { toast(error.message, "error"); }
       }}, "Remove"))));
  return [
    el("h3", {}, "SSH servers"),
    el("p", {class: "muted"}, state.brokered
      ? "Agents run commands on these with ssh HOST COMMAND; gr8s's bastion logs in with the key, which sessions never hold, after checking the server's host key against known_hosts. Commands only: no interactive shell, sftp or forwarding. Use a key made for this alone, and limit it on the server in authorized_keys."
      : "Sessions reach these only with gr8s egress (MULTIGR8_EGRESS=gr8s)."),
    rows.length ? el("table", {class: "flows ssh-servers"}, el("tbody", {}, ...rows)) : el("p", {class: "muted"}, "No SSH servers yet."),
    el("form", {class: "ssh-form", onsubmit: save},
      el("div", {class: "credential-form"}, host, port, user),
      el("label", {class: "ssh-field"}, el("span", {}, "Private key"), key),
      el("label", {class: "ssh-field"},
         el("span", {}, "known_hosts — the server's host keys: ssh-keygen -F HOST from a machine that has logged in, or ssh-keyscan HOST checked against the server"),
         known),
      el("div", {class: "ssh-scope"},
        el("label", {}, everyone, " Every session"), el("label", {}, some, " Only sessions of these projects:")),
      choices,
      el("button", {class: "primary"}, "Save server")),
  ];
}

async function useTemplate(t) {
  try {
    const made = await api("POST", `/api/templates/${encodeURIComponent(t.key)}/use`);
    toast(`Made ${made.kind} ${made.name} from ${t.name}`);
    if (made.kind === "mission") select({kind: "mission", key: made.name});
  } catch (error) { toast(error.message, "error"); }
}

function paletteItems() {
  const items = [
    ...(templateSource() ? [{kind: "do", label: "Save as template…", detail: `this ${templateSource().kind}`, run: saveTemplate}] : []),
    ...(templateSource()?.kind === "session" ? [{kind: "do", label: "Fork this session", detail: titleOf(app.sessions.get(templateSource().from)),
                                                 run: () => forkSession(templateSource().from)},
                                                {kind: "do", label: "Rewind this session…", detail: "a fork from an earlier turn",
                                                 run: () => rewindSession(templateSource().from)}] : []),
    ...templates.map((t) => ({kind: "template", label: `New from template: ${t.name}`, detail: t.kind,
                              run: () => useTemplate(t)})),
    // From a session started to log in, or any claude or codex session already logged in.
    ...((() => {
      const s = templateSource()?.kind === "session" && app.sessions.get(templateSource().from);
      const agent = s && (s.login || (logins.some((l) => l.available && l.agent === s.agent) ? s.agent : null));
      return agent ? [{kind: "do", label: "Save this session's login", detail: `for every ${agent} session`,
                       run: () => saveLogin(s.name, agent)}] : [];
    })()),
    ...logins.filter((l) => l.available).map((l) => ({kind: "do", label: `Log in to ${l.agent} once`,
                                                      detail: l.stored ? "replace the stored login" : "every session shares it",
                                                      run: () => startLogin(l.agent)})),
    ...logins.filter((l) => l.stored).map((l) => ({kind: "do", label: `Forget ${l.agent}'s stored login`, run: () => forgetLogin(l.agent)})),
    {kind: "do", label: "New project…", detail: "a namespace of its own for its sessions' agents", run: newProject},
    ...projectList.filter((p) => !p.deleting).flatMap((p) => [
      {kind: "do", label: `${p.archived ? "Unarchive" : "Archive"} project ${p.name}`, detail: p.namespace,
       run: () => archiveProject(p, !p.archived)},
      {kind: "do", label: `Delete project ${p.name}…`, detail: `and its namespace ${p.namespace}`, run: () => deleteProject(p)}]),
    {kind: "do", label: "New session", run: openNewDialog},
    {kind: "do", label: "New mission", run: openMissionDialog},
    {kind: "go", label: "Inbox", run: () => select({kind: "inbox"})},
    {kind: "go", label: "Review", run: () => select({kind: "review"})},
    {kind: "go", label: "Pinned", run: () => select({kind: "pinned"})},
    {kind: "do", label: "Show the wall", run: () => showView("wall")},
    {kind: "do", label: "Show the panes", run: () => showView("panes")},
    {kind: "do", label: "Select all shown", run: () => { showView("wall"); for (const n of railOrder()) app.marked.add(n); scheduleRail(); }},
    {kind: "do", label: "Save a view…", run: addView},
    {kind: "do", label: "Spend by day", run: showSpend},
    {kind: "do", label: "Add a passkey", run: addPasskey},
    {kind: "do", label: "Passkeys…", run: showPasskeys},
    {kind: "do", label: "Credentials…", detail: "GitHub and other tokens, SSH servers, brokered to sessions", run: showCredentials},
    {kind: "do", label: "Capacity", run: showCapacity},
    {kind: "do", label: "Health", run: showHealth},
    ...Object.entries(LOOKS).filter(([look]) => look !== currentLook())
      .map(([look, name]) => ({kind: "do", label: `Look: ${name}`, detail: "how this browser shows multigr8", run: () => setLook(look)})),
  ];
  for (const v of VIEWS) items.push({kind: "view", label: v.label, run: () => select({kind: "view", key: v.key})});
  for (const v of app.savedViews) items.push({kind: "view", label: v.name, detail: v.query, run: () => select({kind: "saved", key: v.name})});
  for (const m of app.missions.values()) {
    items.push({kind: "mission", label: m.name, detail: m.brief, run: () => select({kind: "mission", key: m.name})});
    items.push({kind: "do", label: `Delete mission ${m.name}…`, detail: m.brief, run: () => deleteMission(m)});
  }
  const projects = new Set([...app.projects.keys(), ...[...app.sessions.values()].map((s) => s.projectName).filter(Boolean)]);
  for (const p of projects) items.push({kind: "project", label: app.projects.get(p)?.title || p, run: () => select({kind: "project", key: p})});
  for (const s of app.sessions.values()) {
    items.push({kind: "session", label: titleOf(s), detail: [stateLabels[s.state], s.name, s.mission].filter(Boolean).join(" · "),
                run: () => openInPane(s.name)});
    items.push({kind: "do", label: `Open ${titleOf(s)} beside`, detail: s.name, run: () => openBeside(s.name)});
  }
  return items;
}

// How well QUERY's letters appear in order in TEXT: higher is better, -1 not at all.
// Letters at the start of words, and next to each other, count for more.
function fuzzy(query, text) {
  const q = query.toLowerCase(), t = text.toLowerCase();
  let score = 0, at = -1, run = 0;
  for (const c of q) {
    if (c === " ") continue;
    const next = t.indexOf(c, at + 1);
    if (next < 0) return -1;
    run = next === at + 1 ? run + 1 : 0;
    score += 1 + run * 2 + (next === 0 || /[\s\-_/.:]/.test(t[next - 1]) ? 3 : 0);
    at = next;
  }
  return score - t.length / 100;
}

function renderPalette() {
  const query = $("#palette-input").value.trim();
  const named = (query
    ? palette.items.map((item) => ({item, score: Math.max(fuzzy(query, item.label), fuzzy(query, `${item.label} ${item.detail || ""}`) - 2)}))
        .filter((x) => x.score >= 0).sort((a, b) => b.score - a.score).map((x) => x.item)
    : palette.items.filter((item) => item.kind !== "session")).slice(0, 30);
  // What the sessions said and did that holds the words, after what is named so.
  const found = palette.found?.query === query ? palette.found.items : [];
  palette.shown = [...named, ...found.slice(0, 30)];
  palette.at = Math.min(palette.at, Math.max(0, palette.shown.length - 1));
  $("#palette-list").replaceChildren(...palette.shown.map((item, i) =>
    el("li", {class: i === palette.at ? "chosen" : "", role: "option", "data-index": String(i)},
       el("span", {class: "palette-kind"}, item.kind), el("span", {class: "palette-label"}, item.label),
       el("span", {class: "palette-detail"}, item.detail || ""))));
  $("#palette-list .chosen")?.scrollIntoView({block: "nearest"});
}

// Search everywhere (multigr8-uuz.4): three letters or more also search the
// sessions' timelines, live lines, screens, changed files and last messages.
let searchTimer = 0;
function searchSoon() {
  clearTimeout(searchTimer);
  const query = $("#palette-input").value.trim();
  if (query.length < 3) { palette.found = null; return; }
  searchTimer = setTimeout(async () => {
    let matches;
    try { matches = await api("GET", `/api/search?q=${encodeURIComponent(query)}`); } catch (_) { return; }
    if ($("#palette-input").value.trim() !== query) return;
    palette.found = {query, items: matches.map((m) => ({
      kind: "found", label: m.title, detail: `${m.where}: ${m.snippet}`, session: m.session,
      run: () => (m.where === "timeline" ? showTimeline(m.session) : openInPane(m.session)),
    }))};
    renderPalette();
  }, 150);
}

function openPalette() {
  palette.found = null;
  palette.items = paletteItems();
  // Templates live in the cluster; the list fills in when they arrive.
  Promise.all([loadTemplates(), loadLogins(), loadProjects()]).then(() => {
    if (!$("#palette").open) return;
    palette.items = paletteItems();
    renderPalette();
  });
  palette.at = 0;
  $("#palette-input").value = "";
  renderPalette();
  $("#palette").showModal();
  $("#palette-input").focus();
}

function runPalette(index) {
  const item = palette.shown[index];
  $("#palette").close();
  if (item) item.run();
}

function followPalette() {
  document.addEventListener("keydown", (event) => {
    if (event.key.toLowerCase() !== "k" || !(event.ctrlKey || event.metaKey) || event.altKey) return;
    // In a terminal, Ctrl+K is the agent's.
    if (event.target.closest(".xterm")) return;
    event.preventDefault();
    if ($("#palette").open) $("#palette").close(); else openPalette();
  });
  $("#palette-input").addEventListener("input", () => { palette.at = 0; renderPalette(); searchSoon(); });
  $("#palette-input").addEventListener("keydown", (event) => {
    if (event.key === "ArrowDown") palette.at = Math.min(palette.shown.length - 1, palette.at + 1);
    else if (event.key === "ArrowUp") palette.at = Math.max(0, palette.at - 1);
    else if (event.key === "Enter") { event.preventDefault(); runPalette(palette.at); return; }
    else return;
    event.preventDefault();
    renderPalette();
  });
  $("#palette-list").addEventListener("click", (event) => {
    const li = event.target.closest("li[data-index]");
    if (li) runPalette(Number(li.dataset.index));
  });
}

// ---------------------------------------------------------------- bulk actions

// Marked sessions, and what can be done to all of them at once (multigr8-eco.3):
// Shift-click marks one, Select all marks every one shown, Escape clears. Each action
// says how many it will touch before it does, then runs eight at a time.
function toggleMark(name) {
  if (app.marked.has(name)) app.marked.delete(name); else app.marked.add(name);
  scheduleRail();
}

async function bulkRun(verb, names, run) {
  let done = 0, failed = 0;
  const queue = [...names];
  await Promise.all(Array.from({length: Math.min(8, queue.length)}, async () => {
    while (queue.length) {
      const name = queue.shift();
      try { await run(name); done++; } catch (_) { failed++; }
    }
  }));
  toast(`${verb} ${done} of ${names.length}${failed ? `; ${failed} failed` : ""}`, failed ? "error" : "info");
}

function bulkActions() {
  const names = () => [...app.marked];
  const path = (name) => `/api/sessions/${encodeURIComponent(name)}`;
  const confirmed = (what) => confirm(`${what} ${app.marked.size} session${app.marked.size === 1 ? "" : "s"}?`);
  const simple = (label, verb, method, suffix) => [label, async () => {
    if (!confirmed(label)) return;
    await bulkRun(verb, names(), (name) => api(method, path(name) + suffix));
    if (method === "DELETE") app.marked.clear();
    scheduleRail();
  }];
  return [
    simple("Stop", "Stopped", "POST", "/stop"),
    simple("Start", "Started", "POST", "/start"),
    simple("Restart", "Restarted", "POST", "/restart"),
    simple("Delete", "Deleted", "DELETE", ""),
    ["Tag", async () => {
      const text = prompt(`Tags to add to ${app.marked.size} sessions, separated by commas:`);
      if (!text) return;
      const add = text.split(/[\s,]+/).filter(Boolean);
      await bulkRun("Tagged", names(), (name) => {
        const tags = [...new Set([...(app.sessions.get(name)?.tags || []), ...add])];
        return api("PATCH", path(name), {tags});
      });
    }],
    ["Move to mission", async () => {
      const mission = prompt(`Move ${app.marked.size} sessions to which mission? (empty: out of any)`, "");
      if (mission === null) return;
      await bulkRun("Moved", names(), (name) => api("PATCH", path(name), {mission: mission.trim()}));
    }],
    ["Broadcast", async () => {
      const text = prompt(`Type into ${app.marked.size} sessions, then Enter:`);
      if (!text) return;
      if (!confirmed("Type into")) return;
      await bulkRun("Typed into", names(), (name) => api("POST", path(name) + "/input", {text, enter: true}));
    }],
    ["Clear", () => { app.marked.clear(); scheduleRail(); }],
  ];
}

// Best of N (multigr8-5co.4): its sessions side by side, and one kept.
async function showCompare(mission) {
  const chosen = new Set([...app.marked].filter((n) => app.sessions.get(n)?.mission === mission));
  const sessions = [...app.sessions.values()].filter((s) => s.mission === mission && (chosen.size < 2 || chosen.has(s.name)))
    .sort((a, b) => a.name.localeCompare(b.name, undefined, {numeric: true}));
  const title = `Compare · ${mission}`;
  openDrawer(title, el("p", {}, "Reading what each changed…"));
  const rows = await Promise.all(sessions.map(async (s) => {
    const [summary, checks] = await Promise.all([
      api("GET", `/api/sessions/${encodeURIComponent(s.name)}/summary`).catch(() => null),
      api("GET", `/api/sessions/${encodeURIComponent(s.name)}/checks`).catch(() => null)]);
    return {s, summary, checks};
  }));
  const keep = async (name) => {
    if (!confirm(`Keep ${titleOf(app.sessions.get(name))} and stop the other ${sessions.length - 1}? They are deleted later.`)) return;
    try {
      await api("POST", `/api/missions/${encodeURIComponent(mission)}/keep`, {session: name});
      toast(`Kept ${titleOf(app.sessions.get(name))}`);
      $("#drawer").close();
    } catch (error) { toast(error.message, "error"); }
  };
  openDrawer(title, el("table", {class: "flows compare"},
    el("thead", {}, el("tr", {}, ...["Take", "State", "Files", "Lines", "Checks", "Age", ""].map((h) => el("th", {}, h)))),
    el("tbody", {}, ...rows.map(({s, summary, checks}) => el("tr", {"data-name": s.name},
      el("td", {}, titleOf(s)),
      el("td", {}, stateBadge(s)),
      el("td", {}, summary ? String(summary.files.length) : "?"),
      el("td", {}, summary ? `+${summary.insertions} −${summary.deletions}` : "?"),
      el("td", {}, checks ? `own ${checks.local.status} · GitHub ${checks.github.status}` : "?"),
      el("td", {}, waited({since: s.created})),
      el("td", {}, el("button", {onclick: () => showReview(s.name)}, "Diff"), " ",
                   s.discarded ? el("span", {class: "muted"}, "discarded")
                               : el("button", {class: "primary", "data-keep": s.name, onclick: () => keep(s.name)}, "Keep")))))));
}

function renderBulk() {
  const bar = $("#bulk");
  // Marks on sessions since gone don't count.
  for (const name of app.marked) if (!app.sessions.has(name)) app.marked.delete(name);
  bar.hidden = app.marked.size === 0;
  $("#select-all").hidden = ["inbox", "review", "missions"].includes(app.selection.kind) || app.marked.size > 0;
  // Best of N: Compare once two or more results are marked (multigr8-dmy.9).
  const bestOf = app.selection.kind === "mission" && app.missions.get(app.selection.key)?.strategy === "bestOf";
  const marked = [...app.marked].filter((n) => app.sessions.get(n)?.mission === app.selection.key);
  $("#compare").hidden = !(bestOf && marked.length >= 2);
  $("#compare").textContent = `Compare ${marked.length} results`;
  if (bar.hidden) return;
  bar.replaceChildren(el("span", {class: "bulk-count"}, `${app.marked.size} marked`),
    ...bulkActions().map(([label, run]) =>
      el("button", {class: label === "Delete" ? "danger" : "", "data-bulk": label, onclick: run}, label)));
}

// ---------------------------------------------------------------- review

// Review (multigr8-5co.1): a card for each finished session, saying what it changed,
// with its diff, Push, Send back (notes for the agent, which then works again),
// Discard and Open.
const review = {cards: new Map()};

function summaryLine(summary) {
  if (!summary) return "Reading what it changed…";
  const files = summary.files.length;
  return [`${files} file${files === 1 ? "" : "s"}`, `+${summary.insertions} −${summary.deletions}`,
          `${summary.commits} commit${summary.commits === 1 ? "" : "s"}`,
          summary.pushed ? (summary.unpushed ? `${summary.unpushed} not pushed` : "pushed") : "not pushed"].join(" · ");
}

// Where a push goes (multigr8-tpo): git push -u origin HEAD, so origin's branch of
// the same name, on the remote's host and path.
function pushTarget(branch, remote) {
  const where = (remote || "").replace(/^[a-z]+:\/\//, "").replace(/\.git$/, "");
  return {label: `origin/${branch || "HEAD"}`, where};
}

const commitsWord = (n) => `${n} commit${n === 1 ? "" : "s"}`;

function reviewCard(s) {
  const element = el("article", {class: "card review-card", tabindex: "0", "data-name": s.name},
    el("header", {class: "card-head"}), el("p", {class: "card-why summary"}), el("ul", {class: "card-files"}),
    el("p", {class: "card-checks"}), el("pre", {class: "card-screen check-output"}), el("div", {class: "card-overlaps"}),
    el("div", {class: "card-actions"}));
  // Before work leaves, a warning when another session changed the same files.
  const overlapping = () => card.overlaps?.length
    ? `${card.overlaps.map((o) => `${o.title} also changed ${o.files.join(", ")}`).join("; ")}. Go ahead anyway?` : null;
  const card = {element, key: null, overlaps: []};
  const run = async (method, path, body, done, after) => {
    try {
      const result = await api(method, `/api/sessions/${encodeURIComponent(s.name)}${path}`, body);
      if (done) toast(typeof done === "function" ? done(result) : done);
      after?.();
    } catch (error) { toast(error.message, "error"); }
  };
  const button = (label, onclick, cls = "") => el("button", {class: cls, "data-act": label.toLowerCase(), onclick}, label);
  element.querySelector(".card-actions").append(
    button("Diff", () => showReview(s.name)),
    button("Run checks", async () => {
      await run("POST", "/check", null, null);
      showChecks(s.name, element, true);
    }),
    button("Push", () => {
      const warning = overlapping();
      if (warning && !confirm(warning)) return;
      run("POST", "/push", null, (r) => r.ok ? `Pushed ${titleOf(s)}` : `Push failed: ${r.output}`);
    }, "primary"),
    button("Open PR", () => run("POST", "/pr", null, (r) => `Opened pull request #${r.number}`)),
    button("Merge", () => {
      const warning = overlapping();
      if (confirm(warning ? `${warning} (Squash-merge ${titleOf(s)}'s pull request.)` : `Squash-merge ${titleOf(s)}'s pull request?`)) {
        run("POST", "/merge", null, `Merged ${titleOf(s)}`);
      }
    }),
    button("Send back", () => {
      const notes = prompt(`Notes for ${titleOf(s)}; it goes back to work on them:`);
      if (!notes || !notes.trim()) return;
      run("POST", "/input", {text: notes.trim(), enter: true}, `Sent ${titleOf(s)} back`);
      // What one session had to be told, the next in its project may be told first
      // (multigr8-uuz.3): offered, not asked, so Send back stays one step.
      if (s.project) {
        toast(`Every new session in ${s.project} could be told this too.`, "info", {label: "Keep as lesson", run: () =>
          api("POST", "/api/lessons", {project: s.project, lesson: notes.trim()})
            .then(() => toast(`Kept a lesson for ${s.project}`)).catch((error) => toast(error.message, "error"))});
      }
    }),
    button("Discard", () => {
      if (confirm(`Discard ${titleOf(s)} and its workspace? Unpushed work is lost.`)) run("DELETE", "", null, `Discarded ${titleOf(s)}`);
    }, "danger"),
    button("Fork", () => forkSession(s.name)),
    button("Open", () => openInPane(s.name)));
  return card;
}

async function showOverlaps(s, card) {
  try {
    card.overlaps = await api("GET", `/api/sessions/${encodeURIComponent(s.name)}/overlaps`);
  } catch (_) { card.overlaps = []; }
  $(".card-overlaps", card.element).replaceChildren(...card.overlaps.map((o) =>
    el("p", {class: "overlap"}, `⚠ ${o.title} also changed ${o.files.join(", ")} `,
       el("button", {"data-tell": o.session, onclick: () =>
         api("POST", `/api/sessions/${encodeURIComponent(o.session)}/input`, {
           text: `Another session (${titleOf(s)}) also changed ${o.files.join(", ")}. Check its branch ${s.branch || ""} before you push, and keep your changes to these files small.`,
           enter: true}).then(() => toast(`Told ${o.title}`)).catch((error) => toast(error.message, "error"))},
         `Tell ${o.title}`))));
}

// A review card's checks (multigr8-5co.2): the repository's own and GitHub's; while
// the own one runs, asked again every two seconds.
async function showChecks(name, element, follow = false) {
  const mark = {passed: "✓ passed", failed: "✗ failed", pending: "… pending", running: "… running", none: "none"};
  try {
    const checks = await api("GET", `/api/sessions/${encodeURIComponent(name)}/checks`);
    $(".card-checks", element).textContent =
      `Checks: own ${mark[checks.local.status] || checks.local.status} · GitHub ${mark[checks.github.status] || checks.github.status}`;
    $(".card-checks", element).dataset.local = checks.local.status;
    const output = checks.local.status === "failed" ? (checks.local.output || "").split("\n").slice(-12).join("\n") : "";
    $(".check-output", element).textContent = output;
    if (follow && checks.local.status === "running" && element.isConnected) setTimeout(() => showChecks(name, element, true), 2000);
  } catch (error) { $(".card-checks", element).textContent = `Checks: ${error.message}`; }
}

function renderReview() {
  const host = $("#review");
  const sessions = [...app.sessions.values()].filter((s) => s.state === "finished")
    .sort((a, b) => (a.since || "").localeCompare(b.since || ""));
  const wanted = new Set(sessions.map((s) => s.name));
  for (const [name, card] of review.cards) if (!wanted.has(name)) { card.element.remove(); review.cards.delete(name); }
  if (!sessions.length) { host.replaceChildren(el("p", {class: "inbox-zero"}, "Nothing finished to review.")); review.cards.clear(); return; }
  host.querySelector(".inbox-zero")?.remove();
  sessions.forEach((s, i) => {
    let card = review.cards.get(s.name);
    if (!card) { card = reviewCard(s); review.cards.set(s.name, card); }
    $(".card-head", card.element).replaceChildren(
      stateBadge(s),
      el("span", {class: "card-title"}, titleOf(s)),
      el("span", {class: "card-meta"}, [s.mission, s.project, `finished ${waited(s)} ago`].filter(Boolean).join(" · ")),
      ...(s.pr ? [el("a", {class: "card-pr", href: s.pr, target: "_blank", rel: "noopener"}, "pull request")] : []));
    // Open PR until there is one; Merge once there is.
    card.element.querySelector('[data-act="open pr"]').hidden = !!s.pr;
    card.element.querySelector('[data-act="merge"]').hidden = !s.pr;
    const key = `${s.state}|${s.since}`;
    if (card.key !== key) {
      card.key = key;
      card.element.querySelector('[data-act="push"]').hidden = true;
      $(".summary", card.element).textContent = summaryLine(null);
      showChecks(s.name, card.element);
      showOverlaps(s, card);
      api("GET", `/api/sessions/${encodeURIComponent(s.name)}/summary`).then((summary) => {
        $(".summary", card.element).textContent = summaryLine(summary);
        const push = card.element.querySelector('[data-act="push"]');
        const target = pushTarget(summary.branch, summary.remote);
        push.hidden = !summary.git || !summary.toPush || !summary.remote;
        push.textContent = `Push ${commitsWord(summary.toPush)} to ${target.label}`;
        push.title = target.where ? `git push to ${target.label} on ${target.where}` : "";
        $(".card-files", card.element).replaceChildren(...summary.files.slice(0, 8).map((f) =>
          el("li", {}, el("code", {}, f.path), f.new ? " new" : ` +${f.added ?? "?"} −${f.removed ?? "?"}`)),
          ...(summary.files.length > 8 ? [el("li", {class: "muted"}, `…and ${summary.files.length - 8} more`)] : []));
      }).catch((error) => { $(".summary", card.element).textContent = error.message; });
    }
    if (host.children[i] !== card.element) host.insertBefore(card.element, host.children[i] || null);
  });
}

// ---------------------------------------------------------------- the inbox

// The Inbox (multigr8-eco.2): a card for each session that needs you, oldest wait
// first, saying why and offering what answers it, by mouse or by key. A card you act
// on leaves until its session's state changes again.
const inbox = {cards: new Map(), handled: new Map(), focus: null};

const inboxKey = (s) => `${s.state}|${s.since}|${(s.approvals || []).map((a) => a.host).join(",")}|${(s.questions || []).map((q) => q.id).join(",")}`;

function inboxSessions() {
  return [...app.sessions.values()]
    .filter((s) => needsYou(s) && inbox.handled.get(s.name) !== inboxKey(s))
    .sort((a, b) => (a.since || "").localeCompare(b.since || ""));
}

function waited(s) {
  const minutes = Math.max(0, Math.round((Date.now() - Date.parse(s.since || Date.now())) / 60000));
  return minutes < 1 ? "just now" : minutes < 60 ? `${minutes} min` : `${Math.round(minutes / 60)} h`;
}

function handled(name) {
  const s = app.sessions.get(name);
  if (s) inbox.handled.set(name, inboxKey(s));
  const next = inboxSessions()[0];
  inbox.focus = next ? next.name : null;
  scheduleRail();
}

function answerQuestion(name, id, answer) {
  return act(name, "POST", `/questions/${encodeURIComponent(id)}`, {answer}, `Answered ${titleOf(app.sessions.get(name) || {name})}`);
}

async function act(name, method, path, body, done) {
  try {
    await api(method, `/api/sessions/${encodeURIComponent(name)}${path}`, body);
    if (done) toast(done);
    handled(name);
  } catch (error) { toast(error.message, "error"); }
}

function inboxCardBody(s) {
  const button = (label, key, run, cls = "") =>
    el("button", {class: cls, title: key ? `${label} (${key})` : label, "data-act": label.toLowerCase(), onclick: run},
       key ? `${label} · ${key}` : label);
  const a = attention(s);
  const why = [];
  if (a) why.push(el("p", {class: `card-why kind-${a.kind}`}, a.kind === "stuck" ? `No change for a while${s.lastLine ? `; last: ${s.lastLine}` : ""}` : a.reason));
  if (a?.kind === "stuck") why.push(el("pre", {class: "card-screen"}, ""));
  // A question is answered in the reply box below: no Answer button on the card.
  const actions = (a?.actions || []).filter((x) => !(a.kind === "question" && !a.asked && x.label === "Answer"))
    .map((x) => {
      const b = button(x.label, x.key, x.go, x.cls);
      if (x.option) b.dataset.option = x.key;
      return b;
    });
  actions.push(button("Open", "o", () => openDecision(s.name)),
               button("Changes", "", () => openOnTab(s.name, "changes")),
               button("Activity", "", () => openOnTab(s.name, "activity")),
               button("Skip", "s", () => handled(s.name)),
               button("Stop", "x", () => act(s.name, "POST", "/stop", null, `Stopping ${titleOf(s)}`), "danger"));
  return {why, actions};
}

function inboxCard(s) {
  const reply = el("form", {class: "card-reply"},
    el("input", {name: "reply", placeholder: "Reply, and press Enter (r)", autocomplete: "off"}));
  reply.addEventListener("submit", (event) => {
    event.preventDefault();
    const text = reply.reply.value.trim();
    if (!text) return;
    reply.reply.value = "";
    // An agent's own question takes the answer; else it is typed to its terminal.
    const asked = app.sessions.get(s.name)?.questions?.[0];
    if (asked) answerQuestion(s.name, asked.id, text);
    else act(s.name, "POST", "/input", {text, enter: true}, `Answered ${titleOf(s)}`);
  });
  const element = el("article", {class: "card", tabindex: "0", "data-name": s.name},
    el("header", {class: "card-head"}), el("div", {class: "card-info"}), reply, el("div", {class: "card-actions"}));
  element.addEventListener("focus", () => { inbox.focus = s.name; });
  return {element, key: null, screen: false};
}

function renderInbox() {
  const host = $("#inbox");
  const sessions = inboxSessions();
  const wanted = new Set(sessions.map((s) => s.name));
  for (const [name, card] of inbox.cards) if (!wanted.has(name)) { card.element.remove(); inbox.cards.delete(name); }
  if (!sessions.length) {
    // Caught up, and what would come here (multigr8-dmy.5).
    host.replaceChildren(el("div", {class: "inbox-zero"}, ...(app.loaded
      ? [el("p", {class: "inbox-zero-title"}, "You're caught up."),
         el("p", {class: "muted"}, "Requests for approval, questions from an agent, and sessions that are stuck or failed appear here.")]
      : [el("p", {}, railEmptyText())])));
    inbox.cards.clear();
    return;
  }
  host.querySelector(".inbox-zero")?.remove();
  if (!wanted.has(inbox.focus)) inbox.focus = sessions[0].name;
  sessions.forEach((s, i) => {
    let card = inbox.cards.get(s.name);
    if (!card) { card = inboxCard(s); inbox.cards.set(s.name, card); }
    const key = `${inboxKey(s)}|${s.detail}|${s.lastLine}|${s.title}`;
    if (card.key !== key) {
      card.key = key;
      const {why, actions} = inboxCardBody(s);
      $(".card-head", card.element).replaceChildren(
        stateBadge(s),
        el("span", {class: "card-title"}, titleOf(s)),
        el("span", {class: "card-meta"}, [s.mission, s.project, `waiting ${waited(s)}`].filter(Boolean).join(" · ")));
      $(".card-info", card.element).replaceChildren(...why);
      $(".card-actions", card.element).replaceChildren(...actions);
      $(".card-reply", card.element).hidden = !(s.state === "needs-you" && !(s.approvals || []).length);
      if (s.state === "stuck") {
        api("GET", `/api/sessions/${encodeURIComponent(s.name)}/screen`).then(({text}) => {
          const pre = card.element.querySelector(".card-screen");
          if (pre) pre.textContent = text.split("\n").slice(-8).join("\n");
        }).catch(() => {});
      }
    }
    card.element.classList.toggle("focused", s.name === inbox.focus);
    // Budget cards no longer go first (usage ceilings replaced budgets): card i is child i.
    if (host.children[i] !== card.element) host.insertBefore(card.element, host.children[i] || null);
  });
}

function inboxKeys(event) {
  if (app.view !== "wall" || app.selection.kind !== "inbox") return;
  if (event.ctrlKey || event.metaKey || event.altKey) return;
  const typing = event.target.closest("input, textarea, select, .xterm");
  if (typing) { if (event.key === "Escape") event.target.blur(); return; }
  const sessions = inboxSessions();
  if (!sessions.length) return;
  const at = Math.max(0, sessions.findIndex((s) => s.name === inbox.focus));
  const card = inbox.cards.get(sessions[at].name);
  const press = (act) => card?.element.querySelector(`[data-act^="${act}"]`)?.click();
  switch (event.key) {
    case "j": inbox.focus = sessions[Math.min(sessions.length - 1, at + 1)].name; break;
    case "k": inbox.focus = sessions[Math.max(0, at - 1)].name; break;
    case "a": press("allow"); break;
    case "d": press("refuse"); break;
    case "r": card?.element.querySelector(".card-reply:not([hidden]) input")?.focus(); event.preventDefault(); return;
    case "n": press("nudge"); break;
    case "o": press("open"); break;
    case "s": press("skip"); break;
    case "x": press("stop"); break;
    case "1": case "2": case "3": case "4": case "5": case "6":
      card?.element.querySelector(`[data-option="${event.key}"]`)?.click(); break;
    default: return;
  }
  event.preventDefault();
  scheduleRail();
  requestAnimationFrame(() => inbox.cards.get(inbox.focus)?.element.scrollIntoView({block: "nearest"}));
}

// ---------------------------------------------------------------- the navigator

// The sidebar's sections, each with a live count (docs/prd.md, "The screen"):
// Inbox, Review, Views, Missions, Projects, Pinned. Choosing an entry sets what the
// list below shows. Counts are taken in one pass over the sessions, once a frame.
const VIEWS = [
  {key: "all", label: "All", test: () => true},
  {key: "running", label: "Running", test: (s) => ["starting", "working", "idle", "needs-you", "stuck"].includes(s.state)},
  {key: "stuck", label: "Stuck", test: (s) => s.state === "stuck"},
  {key: "queued", label: "Queued", test: (s) => s.state === "queued"},
  {key: "finished", label: "Finished", test: (s) => s.state === "finished"},
  {key: "failed", label: "Failed", test: (s) => s.state === "failed"},
  {key: "stopped", label: "Stopped", test: (s) => s.state === "stopped"},
];

// A saved view's query: words, all of which a session must match. key:value matches
// tag, state, agent, mission or project; age>2h and age<30m its age; any other word
// its title. For example: tag:flaky state:working agent:claude age>1h
function viewTest(query) {
  const tests = query.trim().split(/\s+/).filter(Boolean).map((word) => {
    const age = /^age([<>])(\d+)([smhd])$/.exec(word);
    if (age) {
      const seconds = Number(age[2]) * {s: 1, m: 60, h: 3600, d: 86400}[age[3]];
      return (s) => {
        const old = (Date.now() - Date.parse(s.created || 0)) / 1000;
        return age[1] === ">" ? old > seconds : old < seconds;
      };
    }
    const [key, value] = word.includes(":") ? word.split(/:(.*)/) : [null, word];
    const want = value.toLowerCase();
    switch (key) {
      case "tag": return (s) => (s.tags || []).includes(want);
      case "state": return (s) => s.state === want;
      case "agent": return (s) => s.agent === want;
      case "mission": return (s) => s.mission === value;
      case "project": return (s) => s.project === value;
      default: return (s) => (s.title || s.name).toLowerCase().includes(word.toLowerCase());
    }
  });
  return (s) => tests.every((test) => test(s));
}

function savedView(name) { return app.savedViews.find((v) => v.name === name); }

function needsYou(s) { return s.state === "needs-you" || s.state === "stuck" || s.state === "failed"; }

function selectionTest(selection) {
  switch (selection.kind) {
    case "saved": return viewTest(savedView(selection.key)?.query || "");
    // The Inbox is what needs you: asked for you, stuck, or failed.
    case "inbox": return needsYou;
    case "review": return (s) => s.state === "finished";
    case "mission": return (s) => s.mission === selection.key;
    case "missions": return () => false;
    case "project": return (s) => s.projectName === selection.key || s.project === selection.key;
    case "pinned": return (s) => app.pins.has(s.name);
    default: return (VIEWS.find((v) => v.key === selection.key) || VIEWS[0]).test;
  }
}

function selectionLabel(selection) {
  switch (selection.kind) {
    case "saved": return `${selection.key} (${savedView(selection.key)?.query || ""})`;
    case "inbox": return "Inbox";
    case "review": return "Review";
    case "mission": return `Mission: ${missionTitle(selection.key)}`;
    case "missions": return "Missions";
    case "project": return `Project: ${app.projects.get(selection.key)?.title || selection.key}`;
    case "pinned": return "Pinned";
    default: return (VIEWS.find((v) => v.key === selection.key) || VIEWS[0]).label;
  }
}

function select(selection) {
  app.selection = selection;
  app.marked.clear();
  rail.order = null;
  remember("multigr8.selection", selection);
  showView("wall");
}

// The main area shows the Overview (the wall) or the Workspace (the panes, with
// their split controls); the bar's switch goes between them (multigr8-dmy.4).
function showView(view) {
  // The panes stay as they are while hidden, so each terminal keeps its session and
  // where it was scrolled to (tests/workspace.mjs, multigr8-dmy.6).
  app.view = view;
  $("#wall").hidden = view !== "wall";
  $("#workspace").hidden = view !== "panes";
  updateViewToggle();
  if (view === "panes") fitAll();
  scheduleRail();
}

function updateViewToggle() {
  const workspace = $("#view-toggle");
  workspace.textContent = app.panes.length ? `Workspace · ${app.panes.length}` : "Workspace";
  workspace.disabled = app.panes.length === 0;
  workspace.title = app.panes.length ? "The sessions you have open, side by side" : "Open a session to work in it here";
  workspace.setAttribute("aria-pressed", String(app.view === "panes"));
  $("#show-overview").setAttribute("aria-pressed", String(app.view === "wall"));
  $("#workspace-head").textContent = app.panes.length === 1 ? "1 session open" : `${app.panes.length} sessions open`;
}

// The main navigation: Sessions, Missions, Inbox, Review (multigr8-dmy.4).
const mainOf = (selection) => ({inbox: "inbox", review: "review", mission: "missions", missions: "missions"})[selection.kind] || "sessions";
function goMain(where) {
  select(where === "missions" ? {kind: "missions"} : where === "inbox" ? {kind: "inbox"}
       : where === "review" ? {kind: "review"} : {kind: "view", key: "all"});
}
function renderMainNav(counts) {
  for (const button of document.querySelectorAll("[data-main]")) {
    if (mainOf(app.selection) === button.dataset.main) button.setAttribute("aria-current", "page");
    else button.removeAttribute("aria-current");
  }
  $("#main-inbox-count").textContent = counts.inbox ? String(counts.inbox) : "";
  $("#main-inbox-count").classList.toggle("attention", counts.inbox > 0);
  $("#main-review-count").textContent = counts.review ? String(counts.review) : "";
}

// A menu (<details class="menu">) closes when something in it is chosen, on a click
// elsewhere, and on Escape.
function followMenus() {
  document.addEventListener("click", (event) => {
    for (const menu of document.querySelectorAll("details.menu[open]")) {
      if (!menu.contains(event.target) || event.target.closest(".menu-items button")) menu.open = false;
    }
  });
  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape") for (const menu of document.querySelectorAll("details.menu[open]")) menu.open = false;
  });
}

// The look (multigr8-vqn): Quiet, or Acme, after Plan 9's editor: pale-yellow bodies
// under pale-cyan tags on rio's periwinkle, black rules, square corners, one
// monospace face. Chosen per browser; look.js applies it before the page paints.
const LOOKS = {quiet: "Quiet", acme: "Acme"};
const currentLook = () => (document.documentElement.dataset.look === "acme" ? "acme" : "quiet");
function terminalLook(look = currentLook()) {
  if (look !== "acme") {
    return {fontFamily: "'IBM Plex Mono', ui-monospace, Menlo, Consolas, monospace", minimumContrastRatio: 1,
            theme: {background: "#17181c", foreground: "#e8e6e1", cursor: "#8fadff", selectionBackground: "#2453d455"}};
  }
  // Agents draw for dark terminals: xterm raises any colour too faint on yellow.
  return {fontFamily: "'Lucida Console', 'DejaVu Sans Mono', 'IBM Plex Mono', monospace", minimumContrastRatio: 4.5,
          theme: {background: "#ffffea", foreground: "#000000", cursor: "#000000", cursorAccent: "#ffffea",
                  selectionBackground: "#eeee9e", selectionInactiveBackground: "#eeee9e99",
                  black: "#000000", red: "#a01010", green: "#2f6f2f", yellow: "#7a5c00", blue: "#000099",
                  magenta: "#6a2a8a", cyan: "#006a77", white: "#454557",
                  brightBlack: "#454557", brightRed: "#c02020", brightGreen: "#3a7a3a", brightYellow: "#8a6a00",
                  brightBlue: "#2020b0", brightMagenta: "#7a3a9a", brightCyan: "#007a88", brightWhite: "#000000"}};
}
function setLook(look) {
  if (look === "acme") document.documentElement.dataset.look = "acme";
  else delete document.documentElement.dataset.look;
  remember("multigr8.look", look);
  $('meta[name="theme-color"]')?.setAttribute("content", look === "acme" ? "#8888cc" : "#14161a");
  const {theme, fontFamily, minimumContrastRatio} = terminalLook(look);
  for (const pane of app.panes) {
    if (!pane.term) continue;
    Object.assign(pane.term.options, {theme, fontFamily, minimumContrastRatio});
    try { pane.fit?.fit(); } catch (_) { /* not laid out */ }
  }
}

function remember(key, value) {
  try { localStorage.setItem(key, JSON.stringify(value)); } catch (_) { /* private mode */ }
}

function recall(key, fallback) {
  try { return JSON.parse(localStorage.getItem(key) || "null") ?? fallback; } catch (_) { return fallback; }
}

function navigatorCounts() {
  const counts = {inbox: 0, review: 0, pinned: 0, views: new Map(VIEWS.map((v) => [v.key, 0])),
                  saved: new Map(app.savedViews.map((v) => [v.name, 0])), missions: new Map(), projects: new Map()};
  const saved = app.savedViews.map((v) => [v.name, viewTest(v.query)]);
  for (const name of app.missions.keys()) counts.missions.set(name, 0);
  for (const p of app.projects.values()) if (!p.deleting) counts.projects.set(p.name, 0);
  for (const s of app.sessions.values()) {
    if (needsYou(s)) counts.inbox++;
    if (s.state === "finished") counts.review++;
    if (app.pins.has(s.name)) counts.pinned++;
    for (const view of VIEWS) if (view.test(s)) counts.views.set(view.key, counts.views.get(view.key) + 1);
    for (const [name, test] of saved) if (test(s)) counts.saved.set(name, counts.saved.get(name) + 1);
    if (s.mission) counts.missions.set(s.mission, (counts.missions.get(s.mission) || 0) + 1);
    if (s.projectName) counts.projects.set(s.projectName, (counts.projects.get(s.projectName) || 0) + 1);
  }
  return counts;
}

// Until the first snapshot lands, a count of zero would be a claim (multigr8-154).
function countText(count) {
  return app.loaded ? String(count) : "…";
}

function railEmptyText() {
  if (app.loaded) return "No sessions here.";
  return app.connection === "reconnecting" ? "Reconnecting to the server…" : "Loading sessions…";
}

function renderNavigator() {
  const host = $("#navigator");
  const focused = document.activeElement?.closest?.("#navigator [data-nav]")?.dataset.nav;
  const counts = navigatorCounts();
  renderMainNav(counts);
  const selected = (kind, key = "") => app.selection.kind === kind && (app.selection.key || "") === key;
  const entry = (kind, key, label, count, {top = false, title = "", attention = false, phase = ""} = {}) =>
    el("button", {class: `nav-entry ${top ? "top" : "nested"}${selected(kind, key) ? " selected" : ""}${attention && count ? " attention" : ""}`,
                  "data-nav": `${kind}:${key}`, "data-kind": kind, "data-key": key, title, role: "treeitem"},
       ...(phase ? [el("span", {class: `phase-dot phase-${phase.toLowerCase().replace(/ /g, "-")}`, "aria-label": phase})] : []),
       el("span", {class: "nav-label"}, label), el("span", {class: "nav-count"}, countText(count)));
  const section = (id, label, total, entries) => {
    const open = !app.collapsed.has(id);
    return [el("button", {class: "nav-head", "data-nav": `section:${id}`, "data-section": id, "aria-expanded": String(open)},
               el("span", {class: "chevron"}, open ? "▾" : "▸"), el("span", {class: "nav-label"}, label),
               el("span", {class: "nav-count"}, countText(total))),
            ...(open ? (entries.length ? entries : [el("div", {class: "nav-none"}, "none")]) : [])];
  };
  const sum = (map) => [...map.values()].reduce((a, b) => a + b, 0);
  const byName = ([a], [b]) => a.localeCompare(b, undefined, {numeric: true});
  // Archived missions sit behind one entry, opened on request (multigr8-lck.6).
  const archived = (name) => missionPhase(app.missions.get(name) || {}) === "Archived";
  const allMissions = [...counts.missions.entries()].sort(byName);
  const archivedCount = allMissions.filter(([name]) => archived(name)).length;
  const missions = allMissions.filter(([name]) => app.showArchived || !archived(name) || selected("mission", name));
  const projects = [...counts.projects.entries()].sort(byName);
  host.replaceChildren(
    // The built-in views are the Overview's filter bar (multigr8-dmy.5); saved views stay here.
    ...section("views", "Saved views", app.savedViews.length,
               [...app.savedViews.map((v) => entry("saved", v.name, v.name, counts.saved.get(v.name), {title: `${v.query} · Alt-click removes it`})),
                el("button", {class: "nav-entry nested nav-add", "data-nav": "add-view:", "data-add-view": "1"},
                   el("span", {class: "nav-label"}, "+ Save a view…"))]),
    ...section("missions", "Missions", sum(counts.missions),
               missions.map(([name, n]) => {
                 const spend = spendOf([...app.sessions.values()].filter((s) => s.mission === name));
                 const m = app.missions.get(name);
                 return entry("mission", name, missionTitle(name), n,
                              {title: [m ? missionPhase(m) : "", m?.status?.reason, name, spend ? `${dollars(spend)} so far` : ""].filter(Boolean).join(" · "),
                               phase: m ? missionPhase(m) : ""});
               }).concat(archivedCount ? [el("button", {class: "nav-entry nested nav-add", "data-nav": "archived:", "data-show-archived": "1"},
                                               el("span", {class: "nav-label"}, app.showArchived ? `Hide archived (${archivedCount})` : `Archived (${archivedCount})`))] : [])),
    ...section("projects", "Projects", sum(counts.projects),
               projects.map(([name, n]) => {
                 const p = app.projects.get(name);
                 return entry("project", name, p?.title || name, n,
                              {title: p ? [p.problem, p.repo, p.namespace, p.archived ? "archived" : ""].filter(Boolean).join(" · ") : "",
                               phase: p?.phase === "Conflict" ? "Conflict" : ""});
               })),
    entry("pinned", "", "Pinned", counts.pinned, {top: true}));
  if (focused) host.querySelector(`[data-nav="${CSS.escape(focused)}"]`)?.focus();
  renderBulk();
  for (const tab of document.querySelectorAll("[data-quick]")) {
    const on = tab.dataset.quick === "inbox" ? app.selection.kind === "inbox"
                                             : app.selection.kind === "view" && app.selection.key === "all";
    tab.setAttribute("aria-pressed", String(on));
    if (tab.dataset.quick === "inbox") tab.textContent = counts.inbox ? `Inbox · ${counts.inbox}` : "Inbox";
  }
  const shown = railOrder();
  const spend = spendOf(shown.map((name) => app.sessions.get(name)));
  // The Missions page counts missions, not sessions (multigr8-dmy.4).
  const many = app.selection.kind === "missions" ? app.missions.size : shown.length;
  $("#list-head").textContent = [selectionLabel(app.selection), many, spend ? `${dollars(spend)} (estimated)` : ""]
    .filter((part) => part !== "").join(" · ");
}

function followNavigator() {
  const host = $("#navigator");
  host.addEventListener("click", (event) => {
    const head = event.target.closest("[data-section]");
    if (head) {
      const id = head.dataset.section;
      if (app.collapsed.has(id)) app.collapsed.delete(id); else app.collapsed.add(id);
      remember("multigr8.collapsed", [...app.collapsed]);
      scheduleRail();
      return;
    }
    if (event.target.closest("[data-add-view]")) { addView(); return; }
    if (event.target.closest("[data-show-archived]")) { app.showArchived = !app.showArchived; scheduleRail(); return; }
    const item = event.target.closest(".nav-entry");
    if (item && event.altKey && item.dataset.kind === "saved") { removeView(item.dataset.key); return; }
    if (item) {
      select({kind: item.dataset.kind, key: item.dataset.key});
      document.body.classList.remove("rail-open");   // on a phone, back to what was chosen
    }
  });
  host.addEventListener("keydown", (event) => {
    if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
    const items = [...host.querySelectorAll("[data-nav]")];
    const at = items.indexOf(document.activeElement);
    const next = items[Math.max(0, Math.min(items.length - 1, at + (event.key === "ArrowDown" ? 1 : -1)))];
    next?.focus();
    event.preventDefault();
  });
}

function saveView(name, query) {
  app.savedViews = [...app.savedViews.filter((v) => v.name !== name), {name, query}];
  remember("multigr8.views", app.savedViews);
  select({kind: "saved", key: name});
}

function removeView(name) {
  if (!confirm(`Remove the view ${name}?`)) return;
  app.savedViews = app.savedViews.filter((v) => v.name !== name);
  remember("multigr8.views", app.savedViews);
  if (app.selection.kind === "saved" && app.selection.key === name) select({kind: "view", key: "all"});
  else scheduleRail();
}

function addView() {
  const query = prompt("Which sessions? Words they all match, such as\ntag:flaky state:working agent:claude mission:NAME project:OWNER/REPO age>2h");
  if (!query || !query.trim()) return;
  const name = prompt("Its name in the sidebar:", query.trim().slice(0, 30));
  if (name && name.trim()) saveView(name.trim(), query.trim());
}

async function editTags(name) {
  const session = app.sessions.get(name);
  const text = prompt(`Tags for ${titleOf(session)}, separated by commas:`, (session.tags || []).join(", "));
  if (text === null) return;
  try {
    await api("PATCH", `/api/sessions/${encodeURIComponent(name)}`, {tags: text.split(/[\s,]+/).filter(Boolean)});
  } catch (error) { toast(error.message, "error"); }
}

function togglePin(name) {
  if (app.pins.has(name)) app.pins.delete(name); else app.pins.add(name);
  remember("multigr8.pins", [...app.pins]);
  rail.order = null;
  for (const row of rail.rows.values()) row.session = null;   // redraw the stars
  scheduleRail();
}

function scheduleRail() {
  rail.frame ||= requestAnimationFrame(() => { rail.frame = 0; renderRail(); });
}

// The subscription's usage (multigr8-6lz.1, multigr8-dmy.15): each agent's account's
// 5-hour and 7-day windows, as its sessions report them, at the sidebar's foot;
// amber from 80%, red from 90%.
app.usage = {};
const usageTone = (percent) => (percent >= 90 ? "full" : percent >= 80 ? "high" : "");
function resetWords(iso) {
  const at = new Date(iso);
  const time = at.toLocaleTimeString([], {hour: "2-digit", minute: "2-digit"});
  return at.toDateString() === new Date().toDateString() ? time : `${at.toLocaleDateString([], {weekday: "short"})} ${time}`;
}
function renderUsage() {
  const box = $("#usage");
  const now = Date.now();
  const lines = Object.entries(app.usage).map(([agent, windows]) => {
    const live = [["fiveHour", "5h", "5-hour"], ["sevenDay", "7d", "7-day"]]
      .filter(([key]) => windows?.[key] && Date.parse(windows[key].resetsAt) > now);
    if (live.length === 0) return null;
    return el("div", {class: "usage-agent", "data-agent": agent},
      el("span", {class: "usage-name"}, agentNames[agent] || agent),
      ...live.map(([key, label, words]) => {
        const {percent, resetsAt} = windows[key];
        return el("span", {class: `window ${usageTone(percent)}`.trim(), "data-window": key,
                           title: `${agentNames[agent] || agent}: ${percent}% of the ${words} window used; resets ${resetWords(resetsAt)}`},
          `${label} `,
          el("span", {class: "meter", "aria-hidden": "true"}, el("span", {class: "meter-fill", style: `width: ${Math.min(100, percent)}%`})),
          el("b", {}, `${percent}%`));
      }));
  }).filter(Boolean);
  box.hidden = lines.length === 0;
  box.replaceChildren(...lines);
}
setInterval(renderUsage, 60000);

// Spend is what the agent reports, an estimate: always shown as ≈ (multigr8-666.1).
const dollars = (usd) => `≈$${usd < 10 ? usd.toFixed(2) : Math.round(usd)}`;
const spendOf = (sessions) => sessions.reduce((sum, s) => sum + (s.spend?.usd || 0), 0);

// What a row that wants you says (multigr8-6h3): why, and for how long, so the
// Wall answers which session needs you without opening each one.
// What a session wants of you, in one place (multigr8-6h3): its kind, the reason, how
// long, and what answers it, the first being what its row offers. The rail, the Inbox
// and a mission's list all read it.
const LOGIN_REFUSED = /oauth token (?:has )?(?:been )?(?:revoked|expired)|please run \/login|not logged in|invalid (?:api key|bearer token)|authentication_error/i;

function attention(s) {
  const since = waited(s);
  const how = since === "just now" ? "just now" : `for ${since}`;
  const run = (label, key, go, cls = "") => ({label, key, go, cls});
  const restart = run("Restart", "", () => act(s.name, "POST", "/restart", null, `Restarting ${titleOf(s)}`));
  const said = [s.detail, s.lastLine].filter(Boolean).join(" ");
  if (s.approvals?.length) {
    return {kind: "permission", how, reason: `Wants to reach ${s.approvals.map((a) => a.host).join(", ")}`,
            actions: s.approvals.flatMap((a, i) => [
              run(`Allow ${a.host}`, i ? "" : "a", () => act(s.name, "POST", "/approvals", {host: a.host, allow: true}, `${a.host} allowed`), "primary"),
              ...(wildcardOf(a.host) ? [run(`Allow ${wildcardOf(a.host)}`, i ? "" : "w",
                () => act(s.name, "POST", "/approvals", {host: wildcardOf(a.host), allow: true}, `${wildcardOf(a.host)} allowed`))] : []),
              run(`Allow ${a.host} everywhere`, i ? "" : "e", () => act(s.name, "POST", "/approvals", {host: a.host, allow: true, everywhere: true},
                                                                     `${a.host} allowed for every session`)),
              run(`Refuse ${a.host}`, i ? "" : "d", () => act(s.name, "POST", "/approvals", {host: a.host, allow: false}, `${a.host} refused`))])};
  }
  // A question its agent asked through multigr8-mcp (multigr8-cub): its options are
  // the answers, by number too, and the reply box takes any other.
  if (s.questions?.length) {
    const q = s.questions[0];
    return {kind: "question", how, reason: q.text, asked: q,
            actions: q.options.map((o, i) => ({...run(o, String(i + 1), () => answerQuestion(s.name, q.id, o), i ? "" : "primary"), option: true}))};
  }
  // A refused login is no question to answer: the agent needs logging in again.
  if (["needs-you", "stuck", "failed"].includes(s.state) && LOGIN_REFUSED.test(said) && agentNames[s.agent] !== "Bash shell") {
    return {kind: "login", how, reason: `Its login was refused: ${(s.detail || s.lastLine || "").split("\n")[0]}`,
            actions: [run("Log in again", "l", () => startLogin(s.agent), "primary"), restart]};
  }
  if (s.state === "needs-you") {
    return {kind: "question", how, reason: s.detail || "Waiting for your answer",
            actions: [run("Answer", "", () => openInPane(s.name), "primary")]};
  }
  if (s.state === "stuck") {
    return {kind: "stuck", how, reason: `No change ${how}${s.lastLine ? ` · last: ${s.lastLine}` : ""}`, timed: true,
            actions: [run("Nudge", "n", () => act(s.name, "POST", "/input", {text: "", enter: true}, `Nudged ${titleOf(s)}`), "primary"), restart]};
  }
  // An exited agent leaves its Pod up: the workspace and its shell are still there (multigr8-jlb).
  if (s.state === "failed") {
    return {kind: "failed", how, reason: s.detail || "Failed", open: s.phase === "Running",
            actions: [{...restart, cls: "primary"}]};
  }
  if (s.state === "idle") {
    return {kind: "idle", how, reason: `Quiet ${how}: at its prompt, or running something silent`, timed: true, actions: []};
  }
  // A finished turn says what came of it (multigr8-jin): the agent's last words.
  if (s.state === "finished" && agentNames[s.agent] !== "Bash shell") {
    const last = (s.detail || "").split("\n").map((l) => l.trim()).find(Boolean);
    return {kind: "finished", how,
            reason: `Turn complete${last && last !== "finished its turn" ? ` · ${last.length > 140 ? `${last.slice(0, 139)}…` : last}` : ""}`,
            actions: [run("Review", "", () => showReview(s.name), "primary")]};
  }
  return null;
}

function attentionNote(s) {
  const a = attention(s);
  return a && (a.timed ? a.reason : `${a.reason} · ${a.how}${a.open ? " · workspace open" : ""}`);
}

// The times on those rows move with the clock, not with an event.
setInterval(() => {
  for (const row of rail.rows.values()) if (row.session && (attentionNote(row.session) || row.session.lastLineAt)) row.session = null;
  scheduleRail();
}, 60000);

// What its agent says it is doing, through multigr8-mcp's set_status (multigr8-cub).
function toolStatusText(status) {
  return status.total != null ? `${status.text} · ${status.done ?? 0}/${status.total}` : status.text;
}

function railRowContent(session) {
  const children = [
    stateBadge(session),
    el("span", {class: "session-title"}, titleOf(session)),
    el("span", {class: "session-meta"}, [session.title ? null : session.name, session.agent,
                                         // Its cluster, when there is more than one (multigr8-j31).
                                         (app.config?.clusters?.length ?? 0) > 1 ? `on ${session.cluster}` : null,
                                         // Its mission by title, unless that is the session's own.
                                         session.mission ? (missionTitle(session.mission) === titleOf(session) ? null : missionTitle(session.mission)) : session.branch,
                                         session.spend ? dollars(session.spend.usd) : null,
                                         ...(session.tags || []).map((t) => `#${t}`)].filter(Boolean).join(" · ")),
    el("button", {class: `pin${app.pins.has(session.name) ? " on" : ""}`, title: "Pin", "aria-label": "Pin"}, "★"),
    el("button", {class: "tag-edit", title: "Tags", "aria-label": "Tags"}, "#"),
  ];
  const note = attentionNote(session);
  const next = attention(session)?.actions[0];
  if (next) children.push(el("button", {class: `row-action ${next.cls}`, title: next.label}, next.label));
  if (note) {
    children.push(el("span", {class: "session-note"}, note));
  } else if (session.toolStatus && session.state === "working") {
    children.push(el("span", {class: "session-note doing"}, toolStatusText(session.toolStatus)));
  } else if (session.detail && session.state !== "working") {
    children.push(el("span", {class: "session-note"}, session.detail));
  } else if (session.doing || session.lastLine) {
    // Its last meaningful event, and how old it is (multigr8-dmy.2).
    // A working agent's line is live; an older one says how old.
    const live = session.agentState ? session.agentState === "working" : session.state === "working";
    const when = session.lastLineAt && !session.doing && !live ? ` · ${ago(session.lastLineAt)}` : "";
    children.push(el("span", {class: "session-note doing"}, (session.doing || session.lastLine) + when));
  }
  return children;
}

// The Overview (multigr8-dmy.5): a filter bar, Needs attention, and a table of sessions.
function overviewShown() {
  // A mission's sessions are a table of its work items too (multigr8-dmy.9).
  return ["view", "saved", "project", "pinned", "mission"].includes(app.selection.kind) && app.view === "wall";
}
function tableMode() {
  return overviewShown() && !window.matchMedia("(max-width: 700px)").matches;
}
function renderFilterBar() {
  const bar = $("#filter-bar");
  bar.hidden = app.selection.kind !== "view";
  if (bar.hidden) return;
  const counts = new Map(VIEWS.map((v) => [v.key, 0]));
  for (const s of app.sessions.values()) for (const v of VIEWS) if (v.test(s)) counts.set(v.key, counts.get(v.key) + 1);
  const key = JSON.stringify([app.selection.key, [...counts]]);
  if (bar.dataset.key === key) return;
  bar.dataset.key = key;
  bar.replaceChildren(...VIEWS.map((v) => el("button", {"data-filter": v.key, "aria-pressed": String(app.selection.key === v.key),
                                                         onclick: () => select({kind: "view", key: v.key})},
    v.label, el("span", {class: "filter-count"}, String(counts.get(v.key))))));
}
function renderNeedsAttention() {
  const host = $("#needs-attention");
  const sessions = app.selection.kind === "view" && app.selection.key === "all" && app.view === "wall"
    ? [...app.sessions.values()].filter((s) => needsYou(s) || s.approvals?.length)
        .sort((a, b) => (a.since || "").localeCompare(b.since || "")) : [];
  host.hidden = sessions.length === 0;
  const key = JSON.stringify(sessions.map((s) => [s.name, s.state, s.since, s.detail, s.agentState, (s.approvals || []).length]));
  if (host.dataset.key === key) return;
  host.dataset.key = key;
  host.replaceChildren(
    el("h2", {class: "section-title"}, `Needs attention · ${sessions.length}`),
    el("ul", {class: "attention-list"}, ...sessions.slice(0, 8).map((s) => {
      const next = attention(s)?.actions[0];
      return el("li", {"data-attention": s.name, onclick: (event) => { if (!event.target.closest("button")) openDecision(s.name); }},
        stateBadge(s), el("span", {class: "attention-title"}, titleOf(s)),
        el("span", {class: "attention-note"}, attentionNote(s) || ""),
        ...(next ? [el("button", {class: next.cls, onclick: () => next.go()}, next.label)] : []));
    })),
    ...(sessions.length > 8 ? [el("button", {class: "attention-more", onclick: () => goMain("inbox")}, `All ${sessions.length} in the Inbox`)] : []));
}
function repoShort(repo) {
  const m = /([^/:]+\/[^/]+?)(?:\.git)?\/?$/.exec(repo || "");
  return m ? m[1] : "";
}
function tableRowContent(session) {
  const note = attentionNote(session) || session.doing || session.lastLine || session.detail || "";
  const next = attention(session)?.actions[0];
  const updated = session.lastLineAt && session.lastLineAt > (session.since || "") ? session.lastLineAt : session.since;
  return [
    el("span", {class: "cell task"}, el("span", {class: "session-title"}, titleOf(session)),
       el("span", {class: "session-meta"}, [session.agent, session.mission ? missionTitle(session.mission) : session.branch,
                                            session.spend ? dollars(session.spend.usd) : null,
                                            ...(session.tags || []).map((t) => `#${t}`)].filter(Boolean).join(" · "))),
    el("span", {class: "cell state"}, stateBadge(session)),
    el("span", {class: "cell repo", title: session.repo || ""}, repoShort(session.repo) || "—"),
    // The live line, as a tile's (session-note doing), or why it needs you.
    el("span", {class: `cell activity ${attentionNote(session) ? "attention session-note" : "session-note doing"}`, title: note}, note),
    el("span", {class: "cell updated", title: updated || ""}, updated ? ago(updated) : ""),
    // Its next action, as on a tile (multigr8-6h3), and its pin.
    el("span", {class: "cell actions"}, ...(next ? [el("button", {class: `row-action ${next.cls}`, title: next.label}, next.label)] : []),
       ...(session.mission ? [el("button", {class: "open-changes", title: "What this item changed"}, "Changes")] : []),
       el("button", {class: "open-beside icon-button", title: "Open beside the sessions you have open", "aria-label": "Open beside"}, "⧉"),
       el("button", {class: `pin${app.pins.has(session.name) ? " on" : ""}`, title: "Pin", "aria-label": "Pin"}, "★")),
  ];
}

// How long ago ISO was, in words.
function ago(iso) {
  const minutes = Math.max(0, Math.round((Date.now() - Date.parse(iso)) / 60000));
  return minutes < 1 ? "just now" : minutes < 60 ? `${minutes} min ago`
       : minutes < 48 * 60 ? `${Math.round(minutes / 60)} h ago` : `${Math.round(minutes / 1440)} d ago`;
}

// A mission's short title: its brief's first line; its name when it has none (multigr8-dmy.2).
function missionTitle(name) {
  const brief = app.missions.get(name)?.brief || "";
  const first = brief.split("\n").map((l) => l.trim()).find(Boolean);
  return first ? (first.length > 80 ? `${first.slice(0, 79)}…` : first) : name;
}

// A mission's own summary (multigr8-35l): its brief and strategy, how far it has
// got, item by item, and what is blocked, above its sessions.
const strategyWords = {
  parallel: "One session per item", backlog: "Items a few at a time, retried once on failure",
  bestOf: "Best of N on the brief: keep one take", pipeline: "A plan first, then one session per step",
  solo: "One session",
};
// "3 of 8 complete · 2 working · 1 needs attention · 2 queued" (multigr8-dmy.9).
const missionGroups = [
  ["done", "complete", (s) => s.state === "finished" || s.state === "stopped"],
  ["waiting", "need attention", (s) => s.state === "needs-you" || s.state === "stuck"],
  ["failed", "failed", (s) => s.state === "failed"],
  ["working", "working", (s) => ["starting", "working", "idle"].includes(s.state)],
  ["queued", "queued", (s) => s.state === "queued"],
];
const missionView = {key: null};
const groupWords = (g, words, n) => (g === "waiting" && n === 1 ? "needs attention" : words);

function renderMissionSummary() {
  const host = $("#mission-summary");
  const mission = app.selection.kind === "mission" ? app.missions.get(app.selection.key) : null;
  host.hidden = !mission;
  if (!mission) { missionView.key = null; return; }
  const sessions = [...app.sessions.values()].filter((s) => s.mission === mission.name);
  const key = JSON.stringify([mission, sessions.map((s) => [s.name, s.state, s.since, s.detail, s.title])]);
  if (missionView.key === key) return;
  missionView.key = key;
  const counts = Object.fromEntries(missionGroups.map(([g]) => [g, 0]));
  for (const s of sessions) counts[missionGroupOf(s)]++;
  const total = Math.max(sessions.length, mission.items || 0, mission.strategy === "bestOf" ? mission.n || 0 : 0);
  const notMade = total - sessions.length;
  const [first, ...rest] = (mission.brief || "").split("\n");
  const blocked = counts.waiting + counts.failed;
  const planning = missionPhase(mission) === "Planning";
  host.replaceChildren(
    el("h3", {class: "mission-brief"}, first || mission.name),
    missionPhaseLine(mission),
    ...(rest.join("\n").trim() ? [el("details", {}, el("summary", {}, "The whole brief"), el("pre", {class: "plain"}, mission.brief))] : []),
    el("p", {class: "muted mission-meta"}, [strategyWords[mission.strategy] || mission.strategy, mission.agent,
      mission.project, mission.maxRunning ? `at most ${mission.maxRunning} at once` : null,
      mission.spend?.usd ? `${dollars(mission.spend.usd)} so far` : null,
      mission.usageCeiling ? `stops at ${mission.usageCeiling}% of the subscription's usage` : null]
      .filter(Boolean).join(" · ")),
    // Its name, for kubectl and the palette: copyable, not its heading (multigr8-dmy.2).
    el("p", {class: "muted mission-name"}, "Name ", el("code", {}, mission.name),
       el("button", {class: "copy-name", title: "Copy the mission's name", onclick: () =>
         navigator.clipboard?.writeText(mission.name).then(() => toast("Copied")).catch(() => {})}, "Copy")),
    // The bar fills with done work only; the rest is said beside it. A mission still
    // planning its items has nothing to count yet (multigr8-dmy.3).
    ...(planning
      ? [el("div", {class: "mission-progress planning", role: "progressbar", "aria-label": "Planning its items",
                    "aria-busy": "true"}),
         el("p", {class: "mission-counts"}, ["Planning its items",
           ...missionGroups.filter(([g]) => counts[g]).map(([g, words]) => `plan session ${words}`)].join(" · "))]
      : [el("div", {class: "mission-progress", role: "progressbar", "aria-valuemin": "0", "aria-valuemax": String(total),
                    "aria-valuenow": String(counts.done), "aria-label": `${counts.done} of ${total} complete`},
            el("span", {class: "fill", style: `width: ${total ? (100 * counts.done / total).toFixed(1) : 0}%`})),
         el("p", {class: "mission-counts"}, [`${counts.done} of ${total} complete`,
           ...missionGroups.filter(([g]) => g !== "done" && counts[g]).map(([g, words]) => `${counts[g]} ${groupWords(g, words, counts[g])}`),
           ...(notMade > 0 ? [`${notMade} not started`] : [])].join(" · "))]),
    // Its sessions are the table below, each once, blocked work first (multigr8-dmy.2);
    // the items not started yet are listed here (multigr8-dmy.9).
    ...(blocked ? [el("p", {class: "mission-blocked"}, `${blocked} blocked: first below`)] : []),
    ...((() => {
      const waiting = (mission.work || []).filter((w) => !app.sessions.has(w.session));
      return waiting.length ? [el("details", {class: "mission-unstarted"}, el("summary", {}, `Not started (${waiting.length})`),
        el("ol", {}, ...waiting.slice(0, 200).map((w) => el("li", {}, w.title || w.session))))] : [];
    })()));
}

// The Missions page (multigr8-dmy.4): every mission, its state and how far it has got.
function missionProgress(mission) {
  const sessions = [...app.sessions.values()].filter((s) => s.mission === mission.name);
  const counts = Object.fromEntries(missionGroups.map(([g]) => [g, 0]));
  for (const s of sessions) counts[missionGroupOf(s)]++;
  const total = Math.max(sessions.length, mission.items || 0, mission.strategy === "bestOf" ? mission.n || 0 : 0);
  return {counts, total, notMade: total - sessions.length};
}
function renderMissionsIndex() {
  const host = $("#missions-index");
  host.hidden = app.selection.kind !== "missions";
  if (host.hidden) return;
  const missions = [...app.missions.values()].filter((m) => missionPhase(m) !== "Archived" || app.showArchived)
    .sort((a, b) => (b.created || "").localeCompare(a.created || ""));
  host.replaceChildren(missions.length ? el("ol", {class: "missions-list"}, ...missions.map((m) => {
    const {counts, total} = missionProgress(m);
    const phase = missionPhase(m);
    return el("li", {"data-mission": m.name, tabindex: "0", onclick: () => select({kind: "mission", key: m.name}),
                     onkeydown: (event) => { if (event.key === "Enter") select({kind: "mission", key: m.name}); }},
      el("span", {class: `phase phase-${phase.toLowerCase().replace(/ /g, "-")}`}, phase),
      el("span", {class: "missions-title"}, missionTitle(m.name)),
      el("span", {class: "muted missions-meta"}, [strategyWords[m.strategy] || m.strategy, m.project].filter(Boolean).join(" · ")),
      el("span", {class: "mission-progress small", role: "progressbar", "aria-valuemin": "0", "aria-valuemax": String(total),
                  "aria-valuenow": String(counts.done)},
         el("span", {class: "fill", style: `width: ${total ? (100 * counts.done / total).toFixed(1) : 0}%`})),
      el("span", {class: "missions-counts"}, [`${counts.done} of ${total} complete`,
        ...missionGroups.filter(([g]) => g !== "done" && counts[g]).map(([g, words]) => `${counts[g]} ${groupWords(g, words, counts[g])}`)].join(" · ")));
  })) : el("p", {class: "muted"}, "No missions yet. New mission sets many sessions to work on one brief, an item each."));
}

const missionGroupOrder = ["waiting", "failed", "working", "queued", "done"];
function missionGroupOf(s) { return missionGroups.find(([, , test]) => test(s))?.[0] || "working"; }

// A mission's state and only the controls it has (docs/prd.md, Phase 12; multigr8-lck.1).
const missionPhaseWords = {"Planning": "Planning", "Waiting for approval": "Waiting for approval", "Running": "Running",
                           "Paused": "Paused", "Blocked": "Blocked", "Finished": "Finished", "Archived": "Archived"};
async function archiveMission(mission, archived) {
  try {
    await api("POST", `/api/missions/${encodeURIComponent(mission.name)}/archive`, {archived});
    toast(archived ? `Archived ${mission.name}` : `${mission.name} is back`);
  } catch (error) { toast(error.message, "error"); }
}

// Delete says what goes, and may keep the sessions as plain ones (multigr8-lck.6).
function deleteMission(mission) {
  const sessions = [...app.sessions.values()].filter((s) => s.mission === mission.name);
  const running = sessions.filter((s) => !["stopped", "finished", "failed", "queued"].includes(s.state)).length;
  const dialog = el("dialog", {class: "confirm-dialog", id: "delete-mission"});
  const go = async (keepSessions) => {
    dialog.close();
    try {
      await api("POST", `/api/missions/${encodeURIComponent(mission.name)}/delete`, {keepSessions});
      toast(keepSessions ? `Deleted ${mission.name}; its sessions are plain sessions now` : `Deleted ${mission.name} and its sessions`);
      if (app.selection.kind === "mission" && app.selection.key === mission.name) select({kind: "view", key: "all"});
    } catch (error) { toast(error.message, "error"); }
  };
  const [first] = (mission.brief || mission.name).split("\n");
  dialog.append(
    el("h2", {}, `Delete mission “${first}”?`),
    el("p", {}, sessions.length
      ? `It has ${sessions.length} session${sessions.length === 1 ? "" : "s"}${running ? `, ${running} running` : ""}.`
      : "It has no sessions left."),
    el("div", {class: "dialog-actions"},
      el("button", {onclick: () => dialog.close()}, "Cancel"),
      ...(sessions.length ? [el("button", {"data-choice": "keep", onclick: () => go(true)}, "Delete, keep the sessions")] : []),
      el("button", {"data-choice": "all", class: "danger", onclick: () => go(false)},
         sessions.length ? `Delete it and ${sessions.length === 1 ? "its session" : `its ${sessions.length} sessions`}` : "Delete it")));
  dialog.addEventListener("close", () => dialog.remove());
  document.body.append(dialog);
  dialog.showModal();
}

function missionPhase(mission) { return mission.status?.phase || "Running"; }
function missionPhaseLine(mission) {
  const phase = missionPhase(mission);
  const act = (verb, label, title) => el("button", {"data-mission-action": verb, title, onclick: async () => {
    try { await api("POST", `/api/missions/${encodeURIComponent(mission.name)}/${verb}`); }
    catch (error) { toast(error.message, "error"); }
  }}, label);
  const pause = act("pause", "Pause new sessions", "Start nothing new; the sessions already running go on");
  const stop = act("stop", "Stop all sessions", "Stop every session of this mission and start no more; their workspaces are kept");
  const cont = act("continue", "Continue", mission.hold === "stop" ? "Start its stopped sessions again, as the caps allow" : "Start sessions again");
  const archive = el("button", {"data-mission-action": "archive", title: "Out of the sidebar, its record kept",
                                onclick: () => archiveMission(mission, true)}, "Archive");
  const unarchive = el("button", {"data-mission-action": "unarchive", onclick: () => archiveMission(mission, false)}, "Unarchive");
  const remove = el("button", {"data-mission-action": "delete", class: "danger", title: "Delete the mission, and its sessions or not",
                               onclick: () => deleteMission(mission)}, "Delete…");
  const controls = [...(phase === "Paused" ? (mission.hold === "stop" ? [cont] : [cont, stop])
                       : ["Running", "Planning", "Blocked", "Waiting for approval"].includes(phase) ? [pause, stop] : []),
                    ...(phase === "Archived" ? [unarchive] : ["Paused", "Blocked", "Finished"].includes(phase) ? [archive] : []),
                    remove];
  return el("div", {class: "mission-phase"},
    el("span", {class: `phase phase-${phase.toLowerCase().replace(/ /g, "-")}`}, missionPhaseWords[phase] || phase),
    ...(mission.status?.reason ? [el("span", {class: "muted"}, mission.status.reason)] : []),
    ...(controls.length ? [el("span", {class: "mission-actions"}, ...controls)] : []));
}

function renderRail() {
  renderMissionSummary();
  renderMissionsIndex();
  const list = $("#session-list");
  const scroller = list.parentElement;
  const inbox = app.selection.kind === "inbox";
  const review = app.selection.kind === "review";
  $("#inbox").hidden = !inbox;
  $("#review").hidden = !review;
  const missions = app.selection.kind === "missions";
  list.hidden = inbox || review || missions;
  $("#select-all").hidden = inbox || review || missions;
  if (inbox) renderInbox();
  if (review) renderReview();
  const order = inbox || review || missions ? [] : railOrder();
  $("#rail-empty").hidden = inbox || review || missions || (app.loaded && order.length > 0);
  $("#rail-empty").textContent = railEmptyText();
  renderFilterBar();
  renderNeedsAttention();
  const width = list.clientWidth;
  // The Overview is a table of sessions; a mission keeps its tiles, and so does a phone
  // (multigr8-dmy.5).
  const table = tableMode() && !list.hidden;
  list.classList.toggle("table", table);
  $("#table-head").hidden = !table || order.length === 0;
  const rowHeight = table ? TABLE_ROW : TILE_ROW;
  const columns = table ? 1 : Math.max(1, Math.floor((width + TILE_GAP) / (TILE_W + TILE_GAP)));
  const tileWidth = table ? width : Math.max(0, (width - (columns - 1) * TILE_GAP) / columns);
  list.style.height = `${Math.ceil(order.length / columns) * rowHeight}px`;
  const top = scroller.scrollTop - list.offsetTop;
  // Hidden behind the panes, the wall has no tiles in view.
  const shown = app.view === "wall";
  const first = shown ? Math.max(0, (Math.floor(top / rowHeight) - 2) * columns) : 0;
  const last = shown ? Math.min(order.length, (Math.ceil((top + scroller.clientHeight) / rowHeight) + 2) * columns) : 0;
  const visible = new Set(order.slice(first, last));
  for (const [name, row] of rail.rows) {
    if (!visible.has(name)) { row.element.remove(); rail.rows.delete(name); }
  }
  for (let i = first; i < last; i++) {
    const session = app.sessions.get(order[i]);
    const open = app.panes.some((pane) => pane.name === session.name);
    let row = rail.rows.get(session.name);
    if (!row) {
      row = {element: el("li", {tabindex: "0", "data-name": session.name}), session: null, open: null};
      rail.rows.set(session.name, row);
      list.append(row.element);
    }
    const marked = app.marked.has(session.name);
    if (row.session !== session || row.open !== open || row.marked !== marked || row.table !== table) {
      row.marked = marked;
      row.table = table;
      // The edge follows the badge: the agent's state while its workspace is online (multigr8-dmy.1).
      const edge = session.agentState ? agentStateClass[session.agentState] || session.state : session.workspaceState || session.state;
      row.element.className = `session state-${edge}${open ? " open" : ""}${marked ? " marked" : ""}`;
      row.element.replaceChildren(...(table ? tableRowContent(session) : railRowContent(session)));
      row.session = session;
      row.open = open;
    }
    row.element.style.top = `${Math.floor(i / columns) * rowHeight}px`;
    row.element.style.left = `${(i % columns) * (tileWidth + TILE_GAP)}px`;
    row.element.style.width = `${tileWidth}px`;
  }
  let waiting = 0;
  for (const session of app.sessions.values()) if (session.state === "needs-you") waiting++;
  document.title = waiting ? `(${waiting}) multigr8` : "multigr8";
  renderNavigator();
}

// Resting on a tile shows its screen, as its session last pushed it.
function followPeek() {
  const list = $("#session-list");
  const peek = $("#peek");
  let timer = 0, over = null;
  const hide = () => { clearTimeout(timer); over = null; peek.hidden = true; };
  list.addEventListener("mouseover", (event) => {
    const item = event.target.closest("li[data-name]");
    if (!item || item === over) return;
    hide();
    over = item;
    timer = setTimeout(async () => {
      try {
        const {text} = await api("GET", `/api/sessions/${encodeURIComponent(item.dataset.name)}/screen`);
        if (over !== item || !text) return;
        peek.querySelector("pre").textContent = text.split("\n").slice(-24).join("\n");
        const box = item.getBoundingClientRect();
        peek.style.left = `${Math.min(box.left, innerWidth - 620)}px`;
        peek.style.top = `${box.bottom + 6 + 360 < innerHeight ? box.bottom + 6 : Math.max(8, box.top - 366)}px`;
        peek.hidden = false;
      } catch (_) { /* no screen yet */ }
    }, 400);
  });
  list.addEventListener("mouseleave", hide);
  list.parentElement.addEventListener("scroll", hide, {passive: true});
}

function followRail() {
  const list = $("#session-list");
  const open = (event) => {
    const item = event.target.closest("li[data-name]");
    if (!item) return;
    if (event.shiftKey) { toggleMark(item.dataset.name); return; }
    if (event.target.closest(".pin")) { togglePin(item.dataset.name); return; }
    if (event.target.closest(".tag-edit")) { editTags(item.dataset.name); return; }
    if (event.target.closest(".open-beside")) { openBeside(item.dataset.name); return; }
    if (event.target.closest(".open-changes")) { openOnTab(item.dataset.name, "changes"); return; }
    // A row's next action, worked out again for the session as it is now (multigr8-6h3).
    if (event.target.closest(".row-action")) {
      const s = app.sessions.get(item.dataset.name);
      attention(s || {})?.actions[0]?.go();
      return;
    }
    openInPane(item.dataset.name);
    document.body.classList.remove("rail-open");
  };
  list.addEventListener("click", open);
  list.addEventListener("keydown", (event) => { if (event.key === "Enter") open(event); });
  list.parentElement.addEventListener("scroll", scheduleRail, {passive: true});
  window.addEventListener("resize", scheduleRail);
}

// ---------------------------------------------------------------- panes

function setLayout(n) {
  app.layout = n;
  $("#panes").dataset.layout = String(n);
  for (const button of document.querySelectorAll(".layout button")) {
    button.setAttribute("aria-pressed", String(Number(button.dataset.layout) === n));
  }
  while (app.panes.length > n) closePane(app.panes.length - 1);
  app.focused = Math.min(app.focused, Math.max(0, app.panes.length - 1));
  fitAll();
  saveLayout();
}

function saveLayout() {
  try {
    localStorage.setItem("multigr8.layout", JSON.stringify({
      layout: app.layout, panes: app.panes.map((p) => p.name),
    }));
  } catch (_) { /* private mode */ }
}

function openInPane(name) {
  const existing = app.panes.findIndex((pane) => pane.name === name);
  if (existing >= 0) { focusPane(existing); return; }
  let index = app.panes.length < app.layout ? app.panes.length : app.focused;
  if (index < app.panes.length) closePane(index, true);
  const pane = makePane(name);
  app.panes.splice(index, 0, pane);
  $("#panes").replaceChildren(...app.panes.map((p) => p.element));
  placeSplitHandle();
  focusPane(index);
  renderPane(pane);
  showView("panes");
  saveLayout();
  location.hash = name;
}

function focusPane(index) {
  app.focused = index;
  app.panes.forEach((pane, i) => pane.element.classList.toggle("focused", i === index));
  const pane = app.panes[index];
  if (pane && pane.term) pane.term.focus();
}

function closePane(index, keepDom = false) {
  const pane = app.panes[index];
  if (!pane) return;
  disconnect(pane);
  if (pane.term) pane.term.dispose();
  pane.resizeObserver.disconnect();
  app.panes.splice(index, 1);
  if (!keepDom) {
    pane.element.remove();
    if (app.panes.length === 0) showView("wall"); else updateViewToggle();
    saveLayout();
  }
}

function makePane(name) {
  const element = $("#pane-template").content.firstElementChild.cloneNode(true);
  const pane = {name, element, term: null, fit: null, socket: null, retry: 0, wanted: true};
  element.addEventListener("pointerdown", () => focusPane(app.panes.indexOf(pane)));
  element.querySelector(".pane-actions").addEventListener("click", (event) => {
    const action = event.target.closest("button")?.dataset.action;
    if (action) paneAction(pane, action);
  });
  element.querySelector(".pane-tabs").addEventListener("click", (event) => {
    const tab = event.target.closest("[data-tab]")?.dataset.tab;
    if (tab) setPaneTab(pane, tab);
  });
  element.querySelector(".keys").addEventListener("click", (event) => {
    const key = event.target.closest("button")?.dataset.key;
    if (key) sendKey(pane, key, event.target.closest("button"));
  });
  pane.resizeObserver = new ResizeObserver(() => fitPane(pane));
  pane.resizeObserver.observe(element.querySelector(".terminal-host"));
  return pane;
}

function renderPane(pane) {
  const session = app.sessions.get(pane.name);
  const element = pane.element;
  const badge = $(".badge", element);
  // Before the first snapshot a restored pane's session isn't known yet, not gone (multigr8-c9t).
  if (!session && !app.loaded) {
    badge.className = "badge";
    badge.textContent = "…";
    $(".pane-title", element).textContent = pane.name;
    showMessage(pane, "Loading…");
    return;
  }
  if (!session) {
    badge.className = "badge stopped";
    badge.textContent = "Gone";
    $(".pane-title", element).textContent = pane.name;
    showMessage(pane, "This session was deleted.");
    disconnect(pane);
    return;
  }
  badge.replaceWith(stateBadge(session));
  $(".pane-title", element).textContent = titleOf(session);
  // Where it works, then what it runs and where its workspace is (multigr8-dmy.6).
  $(".pane-meta", element).textContent = [[repoShort(session.repo), session.branch].filter(Boolean).join(" @ ") || null, session.agent,
                                          session.workspaceState ? `workspace ${(workspaceStateLabels[session.workspaceState] || session.workspaceState).toLowerCase()}` : null,
                                          session.node,
                                          session.toolStatus ? toolStatusText(session.toolStatus) : null].filter(Boolean).join(" · ");
  const running = session.phase === "Running";
  $('[data-action="stop"]', element).hidden = !(running || session.state === "starting");
  $('[data-action="start"]', element).hidden = running || session.state === "starting";
  $('[data-action="start"]', element).textContent = session.state === "queued" ? "Start now" : "Start";
  $('[data-action="review"]', element).disabled = !running;
  renderApprovals(pane, session);
  if (running) {
    if (pane.booting) leaveBoot(pane); else hideMessage(pane);
    if (!pane.socket) connect(pane);
  } else if (session.state === "starting" && session.boot) {
    disconnect(pane);
    showBoot(pane, session.boot);
  } else {
    disconnect(pane);
    const why = {
      starting: `Starting${session.detail ? `: ${session.detail}` : "…"}`,
      queued: `Queued: ${session.detail || "waiting"}. Start now runs it at once.`,
      stopped: "Stopped. The workspace is kept; Start runs the agent again.",
      failed: `The Pod failed${session.detail ? `: ${session.detail}` : "."} Start makes a new one on the same workspace.`,
    }[session.state] || session.state;
    showMessage(pane, why);
  }
}

// The wildcard an approval may offer instead of its host: *. and its parent domain,
// when that is itself a name under a domain (api.github.com: *.github.com; pypi.org:
// none, *.org being every .org).
function wildcardOf(host) {
  const parent = host.split(".").slice(1);
  return parent.length >= 2 ? `*.${parent.join(".")}` : null;
}

function renderApprovals(pane, session) {
  const box = $(".approvals", pane.element);
  box.replaceChildren(...(session.approvals || []).map((approval) => {
    const wildcard = wildcardOf(approval.host);
    const every = wildcard && el("input", {type: "checkbox", class: "approval-wildcard"});
    const target = () => (every?.checked ? wildcard : approval.host);
    return el("div", {class: "approval"},
      el("span", {}, "Wants to reach "), el("strong", {}, approval.host),
      wildcard ? el("label", {class: "muted", title: `Any name under ${wildcard.slice(2)}, not ${wildcard.slice(2)} itself`},
                    every, ` all of ${wildcard}`) : "",
      el("button", {class: "primary", onclick: () => answer(session.name, target(), true)}, "Allow"),
      el("button", {title: "Allow it for every session, now and later; Settings › Network lists these",
                    onclick: () => answer(session.name, target(), true, true)}, "Allow everywhere"),
      el("button", {onclick: () => answer(session.name, approval.host, false)}, "Refuse"));
  }));
}

// Open a session on a tab (multigr8-dmy.8).
function openOnTab(name, tab) {
  openInPane(name);
  const pane = app.panes.find((p) => p.name === name);
  if (pane) setPaneTab(pane, tab);
  return pane;
}

// Open a session with what it waits on in view (multigr8-dmy.8): an approval's Allow
// focused, a question's terminal, a failure's activity, a finished turn's changes.
function openDecision(name) {
  const s = app.sessions.get(name);
  const kind = s ? attention(s)?.kind : null;
  const tab = kind === "failed" ? "activity" : kind === "finished" ? "changes" : "terminal";
  const pane = openOnTab(name, tab);
  if (!pane) return;
  pane.element.dataset.decision = kind || "";
  if (kind === "permission") {
    requestAnimationFrame(() => {
      const box = $(".approvals", pane.element);
      box.scrollIntoView({block: "nearest"});
      box.classList.add("flash");
      setTimeout(() => box.classList.remove("flash"), 1600);
      box.querySelector("button.primary")?.focus();
    });
  } else if (kind === "question" || kind === "stuck" || kind === "login") {
    pane.term?.focus();
  }
}

async function answer(name, host, allow, everywhere = false) {
  try {
    await api("POST", `/api/sessions/${encodeURIComponent(name)}/approvals`, {host, allow, everywhere});
    toast(everywhere ? `${host} allowed for every session` : `${host} ${allow ? "allowed" : "refused"} for ${name}`);
  } catch (error) { toast(error.message, "error"); }
}

// The boot log: a starting session's steps, printed as each begins, as a machine
// prints its boot, with the step under way spinning and timed. It scrolls away as the
// terminal arrives.
const BOOT_SPINNER = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";
const calm = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches;

function showBoot(pane, steps) {
  const box = $(".pane-message", pane.element);
  if (!pane.booting) {
    pane.booting = {printed: new Set()};
    box.replaceChildren(el("div", {class: "boot-log", role: "log", "aria-live": "polite"}));
    box.classList.add("boot");
  }
  // What has happened, and the step under way; what is still to come isn't printed yet.
  // Nothing is under way after a failure: the log stops there.
  const failed = steps.findIndex((s) => s.state === "failed");
  const todo = steps.findIndex((s) => s.state === "todo");
  const now = failed >= 0 && failed < todo ? -1 : todo;
  const shown = steps.filter((s, i) => s.state !== "todo" || i === now);
  const log = $(".boot-log", box);
  let delay = 0;   // fresh lines type one after another
  log.replaceChildren(...shown.map((step) => {
    const current = step.state === "todo";
    const fresh = !pane.booting.printed.has(step.label);
    pane.booting.printed.add(step.label);
    const text = el("span", {class: "boot-text"}, step.label);
    const start = delay;
    if (fresh) delay += step.label.length * 22 + 120;
    return el("div", {class: `boot-line ${current ? "now" : step.state}${fresh && !calm() ? " typing" : ""}`,
                      style: `--chars: ${step.label.length}; --delay: ${start}ms`},
      el("span", {class: "boot-mark"}, step.state === "done" ? "✓" : step.state === "failed" ? "✗" : calm() ? "▸" : BOOT_SPINNER[0]),
      text,
      el("span", {class: current ? "boot-cursor" : "boot-cursor-slot"}),
      el("span", {class: "boot-time", "data-since": step.since || "", "data-until": step.until || ""}),
      step.note ? el("div", {class: "boot-note"}, step.note) : "");
  }));
  box.hidden = false;
  $(".terminal-host", pane.element).hidden = true;
  tickBoot();
}

function leaveBoot(pane) {
  const box = $(".pane-message", pane.element);
  pane.booting = null;
  if (calm()) { hideMessage(pane); box.classList.remove("boot"); return; }
  box.classList.add("leaving");
  setTimeout(() => { hideMessage(pane); box.classList.remove("boot", "leaving"); }, 450);
  $(".terminal-host", pane.element).classList.add("arriving");
}

function bootSeconds(seconds) {
  return seconds < 60 ? `${seconds}s` : `${Math.floor(seconds / 60)}m ${String(seconds % 60).padStart(2, "0")}s`;
}

let bootFrame = 0;
function tickBoot() {
  const times = document.querySelectorAll(".boot-time");
  if (!times.length) return;
  bootFrame = (bootFrame + 1) % BOOT_SPINNER.length;
  if (!calm()) for (const mark of document.querySelectorAll(".boot-line.now .boot-mark")) mark.textContent = BOOT_SPINNER[bootFrame];
  for (const time of times) {
    const since = Date.parse(time.dataset.since), until = Date.parse(time.dataset.until);
    const end = Number.isNaN(until) ? Date.now() : until;
    time.textContent = Number.isNaN(since) ? "" : bootSeconds(Math.max(0, Math.round((end - since) / 1000)));
  }
}
setInterval(tickBoot, 100);

function showMessage(pane, text) {
  const box = $(".pane-message", pane.element);
  pane.booting = null;
  box.classList.remove("boot", "leaving");
  box.textContent = text;
  box.hidden = false;
  $(".terminal-host", pane.element).hidden = true;
}

function hideMessage(pane) {
  $(".pane-message", pane.element).hidden = true;
  $(".terminal-host", pane.element).hidden = (pane.tab || "terminal") !== "terminal";
}

// A session's tabs (multigr8-dmy.6): its Terminal, or its Changes, Activity or Network,
// drawn in the pane by the panels the drawer used to hold.
async function setPaneTab(pane, tab) {
  pane.tab = tab;
  const element = pane.element;
  for (const button of element.querySelectorAll("[data-tab]")) button.setAttribute("aria-selected", String(button.dataset.tab === tab));
  const panel = $(".pane-panel", element);
  const terminal = tab === "terminal";
  panel.hidden = terminal;
  if (!$(".pane-message", element).hidden && terminal) {
    // A starting or stopped session keeps its message in place of the terminal.
  } else {
    $(".terminal-host", element).hidden = !terminal;
  }
  element.classList.toggle("tabbed", !terminal);
  if (terminal) { fitPane(pane); pane.term?.focus(); return; }
  const into = {title: $(".panel-title", element), body: $(".panel-body", element), actions: $(".panel-actions", element)};
  if (tab === "changes") await showReview(pane.name, into);
  if (tab === "activity") await showTimeline(pane.name, false, into);
  if (tab === "network") await showNetwork(pane.name, into);
}

// One pane filling the workspace, and back (multigr8-dmy.6).
function maximizePane(pane) {
  const on = !pane.element.classList.contains("maximized");
  for (const p of app.panes) p.element.classList.toggle("maximized", on && p === pane);
  $("#panes").classList.toggle("has-max", on);
  $('[data-action="maximize"]', pane.element).setAttribute("aria-pressed", String(on));
  fitAll();
}

// Open a session beside the ones open, making room when the layout is full.
function openBeside(name) {
  if (app.panes.some((p) => p.name === name)) { openInPane(name); return; }
  if (app.panes.length >= app.layout && app.layout < 4) setLayout(app.layout === 1 ? 2 : 4);
  app.focused = app.panes.length;
  openInPane(name);
}

async function paneAction(pane, action) {
  const name = pane.name;
  const path = `/api/sessions/${encodeURIComponent(name)}`;
  try {
    if (action === "close") { closePane(app.panes.indexOf(pane)); return; }
    if (action === "stop") { await api("POST", `${path}/stop`); toast(`Stopping ${name}`); }
    if (action === "start") { await api("POST", `${path}/start`); toast(`Starting ${name}`); }
    if (action === "delete") {
      if (!confirm(`Delete ${name} and its workspace? Unpushed work is lost.`)) return;
      await api("DELETE", path);
      closePane(app.panes.indexOf(pane));
      toast(`Deleted ${name}`);
    }
    // Changes, Activity and Network are the pane's own tabs (multigr8-dmy.6).
    if (action === "review") await setPaneTab(pane, "changes");
    if (action === "network") await setPaneTab(pane, "network");
    if (action === "timeline") await setPaneTab(pane, "activity");
    if (action === "maximize") maximizePane(pane);
  } catch (error) { toast(error.message, "error"); }
}

// ---------------------------------------------------------------- terminals

const keyBytes = {
  esc: "\x1b", tab: "\t", "c-c": "\x03", left: "\x1b[D", up: "\x1b[A", down: "\x1b[B",
  right: "\x1b[C", pipe: "|", tilde: "~", slash: "/",
};

function sendKey(pane, key, button) {
  if (key === "ctrl") {
    app.ctrl = !app.ctrl;
    for (const b of document.querySelectorAll('[data-key="ctrl"]')) b.classList.toggle("on", app.ctrl);
    pane.term?.focus();
    return;
  }
  send(pane, keyBytes[key]);
  pane.term?.focus();
}

const encoder = new TextEncoder();

function send(pane, text) {
  if (pane.socket && pane.socket.readyState === WebSocket.OPEN) {
    pane.socket.send(encoder.encode(text));
  }
}

function ensureTerminal(pane) {
  if (pane.term) return;
  const term = new Terminal({
    cursorBlink: true, fontSize: window.innerWidth < 700 ? 12 : 13, scrollback: 5000,
    // IBM Plex Mono on deep graphite (multigr8-dmy.11), or the Acme look's (multigr8-vqn).
    ...terminalLook(),
    allowProposedApi: false,
  });
  const fit = new FitAddon.FitAddon();
  term.loadAddon(fit);
  term.open($(".terminal-host", pane.element));
  // What tmux copies (a drag, in its copy mode) reaches the clipboard by OSC 52,
  // "52;SELECTION;BASE64", tmux leaving SELECTION empty. Written only: a query ("?")
  // would type the user's clipboard into the session.
  term.parser.registerOscHandler(52, (data) => {
    const [selection, encoded] = data.split(";");
    if (encoded === undefined || encoded === "?" || !(selection === "" || selection.includes("c"))) return true;
    try {
      const bytes = Uint8Array.from(atob(encoded), (c) => c.charCodeAt(0));
      navigator.clipboard?.writeText(new TextDecoder().decode(bytes)).catch(() => {});
    } catch {}
    return true;
  });
  // A selection made with Shift held (past tmux's mouse) copies with Ctrl+C, which
  // otherwise interrupts; Ctrl+Shift+C always copies.
  term.attachCustomKeyEventHandler((event) => {
    if (event.type !== "keydown" || !event.ctrlKey || event.key.toLowerCase() !== "c") return true;
    if (!event.shiftKey && !term.hasSelection()) return true;
    if (term.hasSelection()) navigator.clipboard?.writeText(term.getSelection());
    event.preventDefault();
    return false;
  });
  term.onData((data) => {
    if (app.ctrl && data.length === 1) {
      const code = data.toUpperCase().charCodeAt(0);
      if (code >= 64 && code <= 95) data = String.fromCharCode(code - 64);
      app.ctrl = false;
      for (const b of document.querySelectorAll('[data-key="ctrl"]')) b.classList.remove("on");
    }
    send(pane, data);
  });
  term.onBinary((data) => {
    if (pane.socket?.readyState === WebSocket.OPEN) {
      pane.socket.send(Uint8Array.from(data, (c) => c.charCodeAt(0)));
    }
  });
  term.onResize(({cols, rows}) => sendSize(pane, cols, rows));
  pane.term = term;
  pane.fit = fit;
}

function sendSize(pane, cols, rows) {
  if (pane.socket?.readyState === WebSocket.OPEN) {
    pane.socket.send(JSON.stringify({type: "resize", cols, rows}));
  }
}

function fitPane(pane) {
  if (!pane.fit || $(".terminal-host", pane.element).hidden) return;
  try { pane.fit.fit(); } catch (_) { /* not laid out yet */ }
}

function fitAll() {
  requestAnimationFrame(() => {
    // Side by side only while each pane can hold a readable terminal; else stacked.
    const panes = $("#panes");
    panes.classList.toggle("stacked", app.layout > 1 && panes.clientWidth > 0 && panes.clientWidth / 2 < PANE_MIN_WIDTH);
    placeSplitHandle();
    app.panes.forEach(fitPane);
  });
}
const PANE_MIN_WIDTH = 560;   // about 70 columns of terminal text (multigr8-dmy.6)

// Two panes side by side share the width as the operator drags the line between them.
function applySplit(fraction) {
  const panes = $("#panes");
  app.split = Math.min(0.75, Math.max(0.25, fraction));
  panes.style.setProperty("--split-a", `${app.split}fr`);
  panes.style.setProperty("--split-b", `${1 - app.split}fr`);
}
function placeSplitHandle() {
  const panes = $("#panes");
  let handle = $("#split-handle");
  const wanted = app.layout === 2 && app.panes.length === 2 && !panes.classList.contains("stacked") && !panes.classList.contains("has-max");
  if (!wanted) { handle?.remove(); return; }
  if (!handle) {
    handle = el("div", {id: "split-handle", role: "separator", "aria-orientation": "vertical", "aria-label": "Resize the split",
                        tabindex: "0", title: "Drag to share the width"});
    handle.addEventListener("pointerdown", (event) => {
      handle.setPointerCapture(event.pointerId);
      const move = (e) => {
        const box = panes.getBoundingClientRect();
        applySplit((e.clientX - box.left) / box.width);
        placeSplitHandle();
      };
      const up = () => { handle.removeEventListener("pointermove", move); remember("multigr8.split", app.split); fitAll(); };
      handle.addEventListener("pointermove", move);
      handle.addEventListener("pointerup", up, {once: true});
    });
    handle.addEventListener("keydown", (event) => {
      const step = {ArrowLeft: -0.05, ArrowRight: 0.05}[event.key];
      if (step) { applySplit((app.split ?? 0.5) + step); remember("multigr8.split", app.split); fitAll(); }
    });
  }
  if (handle.parentElement !== panes) panes.append(handle);
  handle.style.left = `calc(${(app.split ?? 0.5) * 100}% - 4px)`;
}

function connect(pane) {
  ensureTerminal(pane);
  fitPane(pane);
  const scheme = location.protocol === "https:" ? "wss" : "ws";
  const socket = new WebSocket(`${scheme}://${location.host}/ws/sessions/${encodeURIComponent(pane.name)}/terminal`);
  socket.binaryType = "arraybuffer";
  pane.socket = socket;
  socket.onopen = () => {
    pane.term.reset();
    sendSize(pane, pane.term.cols, pane.term.rows);
  };
  socket.onmessage = (event) => {
    if (typeof event.data === "string") {
      const message = JSON.parse(event.data);
      if (message.type === "error") pane.term.write(`\r\n\x1b[31m${message.message}\x1b[0m\r\n`);
      if (message.type === "exit") pane.term.write("\r\n\x1b[2m[detached]\x1b[0m\r\n");
      return;
    }
    // Only a terminal that shows something has attached: a failed attach opens too,
    // then says why and closes, and must go on backing off (multigr8-20k.8).
    pane.retry = 0;
    pane.term.write(new Uint8Array(event.data));
  };
  socket.onclose = () => {
    if (pane.socket !== socket) return;
    pane.socket = null;
    // A dropped connection ends only the viewer: attach again, as tmux keeps
    // everything, unless the session stopped meanwhile.
    const session = app.sessions.get(pane.name);
    if (app.panes.includes(pane) && session && session.phase === "Running") {
      const delay = Math.min(10000, 500 * 2 ** pane.retry++);
      // Say it goes on trying, so a refusal on screen doesn't read as the end (multigr8-bb1).
      if (pane.term && pane.retry > 1) pane.term.write(`\x1b[2m[trying again in ${Math.round(delay / 1000)} s]\x1b[0m\r\n`);
      setTimeout(() => { if (!pane.socket && app.panes.includes(pane)) renderPane(pane); }, delay);
    }
  };
}

function disconnect(pane) {
  if (pane.socket) {
    const socket = pane.socket;
    pane.socket = null;
    socket.close();
  }
}

// ---------------------------------------------------------------- drawers

// Spend by day (multigr8-666.5): what agents reported, the last 30 days.
async function showSpend() {
  let spend;
  try { spend = await api("GET", "/api/spend"); } catch (error) { toast(error.message, "error"); return; }
  const most = Math.max(...spend.days.map((d) => d.usd), 0.01);
  const total = spend.days.reduce((sum, d) => sum + d.usd, 0);
  openDrawer("Spend by day", [
    el("p", {class: "muted"}, `${dollars(total)} in the last ${spend.days.length} days, as agents reported it: an estimate.`),
    el("div", {class: "spend-days", role: "img", "aria-label": "Spend per day"},
      ...spend.days.map((d) => el("div", {class: "spend-day", title: `${d.day}: ${dollars(d.usd)}`, "data-day": d.day},
        el("span", {class: "spend-bar", style: `height: ${Math.round(100 * d.usd / most)}%`}),
        el("span", {class: "spend-label"}, d.day.slice(8))))),
    el("table", {class: "flows"}, el("tbody", {},
      ...spend.days.filter((d) => d.usd > 0).reverse().map((d) => el("tr", {}, el("td", {}, d.day), el("td", {}, dollars(d.usd)))))),
  ]);
}

// Health (multigr8-666.4): the GUI's own figures.
async function showHealth() {
  let h;
  try { h = await api("GET", "/api/health"); } catch (error) { toast(error.message, "error"); return; }
  const mib = (bytes) => `${Math.round(bytes / 2 ** 20)} MiB`;
  const ago = (s) => s < 60 ? `${s} s` : `${Math.floor(s / 60)} min`;
  const row = (label, value, bad = false) => el("tr", {class: bad ? "bad" : ""}, el("th", {}, label), el("td", {}, value));
  openDrawer("Health", el("table", {class: "flows health"}, el("tbody", {},
    row("Sessions known", String(h.sessions)),
    row("Terminals open", String(h.terminals)),
    row("Event streams open", String(h.eventStreams)),
    row("Heap", `${mib(h.heapUsed)} of ${mib(h.heapSize)}`, h.heapUsed > 0.9 * h.heapSize),
    row("Threads", String(h.threads)),
    row("Hooks refused, last minute", String(h.hookRefusedPerMinute), h.hookRefusedPerMinute >= 30),
    row("Event files followed", String(h.hookStreams)),
    row("Event lines dropped", String(h.hookLinesDropped), h.hookLinesDropped > 0),
    ...(h.clusters?.length > 1 ? h.clusters.map((c) => row(`Cluster ${c.name}`,
      [c.failure ? `can't be reached: ${c.failure}` : "answers", c.pullFailure ? `pull Secret not refreshed: ${c.pullFailure}` : null].filter(Boolean).join("; "),
      !!(c.failure || c.pullFailure))) : []),
    ...h.watches.map((w) => row(`Watch ${w.path.split("/").slice(-1)[0]}`, `heard from ${ago(w.lag)} ago`, w.lag > 600)))));
}

// Capacity (multigr8-666.3): each node, what is free on it, its sessions.
async function showCapacity() {
  const gib = (bytes) => `${(bytes / 2 ** 30).toFixed(1)} GiB`;
  const cores = (n) => `${Number(n.toFixed(2))}`;
  let capacity;
  try { capacity = await api("GET", "/api/capacity"); } catch (error) { toast(error.message, "error"); return; }
  if (!capacity.known) {
    openDrawer("Capacity", el("p", {}, "The cluster's nodes can't be read with the GUI's account, so the queue doesn't limit sessions by them."));
    return;
  }
  const queued = [...app.sessions.values()].filter((s) => s.state === "queued").length;
  openDrawer("Capacity", [
    el("p", {class: "muted"}, `${capacity.nodes.filter((n) => n.ready).length} ready · ${queued} queued. A session starts only where its requests fit.`),
    el("table", {class: "flows capacity"},
      el("thead", {}, el("tr", {}, ...["Node", "CPU free", "Memory free", "Sessions"].map((h) => el("th", {}, h)))),
      el("tbody", {}, ...capacity.nodes.map((n) => el("tr", {"data-node": n.name, class: n.ready ? "" : "muted"},
        el("td", {}, n.name, n.ready ? "" : " (not ready)"),
        el("td", {}, n.cpu == null ? "–" : `${cores(n.freeCpu)} of ${cores(n.cpu)}`),
        el("td", {}, n.memory == null ? "–" : `${gib(n.freeMemory)} of ${gib(n.memory)}`),
        el("td", {class: "node-sessions"}, n.sessions.length ? n.sessions.map((name) => titleOf(app.sessions.get(name) || {name})).join(", ") : "none")))))]);
}

// A panel: the drawer, or a pane's Changes, Activity or Network tab when TARGET is one
// ({title, body, actions} elements of the pane, multigr8-dmy.6).
function openPanel(target, title, body, actions = []) {
  if (!target) return openDrawer(title, body, actions);
  target.title.textContent = title;
  target.body.replaceChildren(...[body].flat());
  target.actions.replaceChildren(...actions);
}

function openDrawer(title, body, actions = []) {
  $("#drawer-title").textContent = title;
  $("#drawer-body").replaceChildren(...[body].flat());
  $("#drawer-actions").replaceChildren(...actions);
  if (!$("#drawer").open) $("#drawer").showModal();
}

function diffView(patch) {
  const pre = el("pre", {class: "diff"});
  for (const line of patch.split("\n")) {
    let kind = "";
    if (line.startsWith("+++") || line.startsWith("---") || line.startsWith("diff --git")) kind = "file";
    else if (line.startsWith("@@")) kind = "hunk";
    else if (line.startsWith("+")) kind = "add";
    else if (line.startsWith("-")) kind = "del";
    pre.append(el("span", {class: kind}, line + "\n"));
  }
  return pre;
}

async function showReview(name, into = null) {
  const openDrawer = (...a) => openPanel(into, ...a);
  openDrawer(`Review · ${name}`, el("p", {}, "Reading the workspace…"));
  let review;
  try {
    review = await api("GET", `/api/sessions/${encodeURIComponent(name)}/review`);
  } catch (error) {
    // Said in the panel, with a way to try again, not left reading (multigr8-4bv).
    openDrawer(`Review · ${name}`, [el("p", {class: "error"}, `Couldn't read the workspace: ${error.message}`)],
               [el("button", {class: "primary", onclick: () => showReview(name)}, "Retry")]);
    return;
  }
  if ("nowork" in review) {
    openDrawer(`Review · ${name}`, el("p", {class: "muted"}, "This session has no workspace (~/work) to review."));
    return;
  }
  if ("nogit" in review) {
    const files = (review.files || "").split("\n").filter(Boolean);
    openDrawer(`Review · ${name}`, [
      el("p", {}, "This workspace isn't a Git repository, so Review can't show what changed or push it. " +
                  "Its files are below; run git init in the session to track changes."),
      el("h3", {}, `Files (${files.length}${files.length >= 500 ? "+" : ""})`),
      files.length ? el("pre", {class: "plain"}, files.join("\n")) : el("p", {class: "muted"}, "No files yet."),
    ]);
    return;
  }
  const section = (title, text) => text && text.trim()
    ? [el("h3", {}, title), el("pre", {class: "plain"}, text.trim())] : [];
  const ahead = Number(review.ahead || 0);
  const remote = review.remote && review.remote !== "none" ? review.remote : null;
  const target = pushTarget(review.branch, remote);
  const uncommitted = (review.status || "").split("\n").filter((l) => l && !l.startsWith("##")).length;
  const push = el("button", {class: "primary", onclick: async () => {
    push.disabled = true;
    try {
      const result = await api("POST", `/api/sessions/${encodeURIComponent(name)}/push`);
      toast(result.ok ? `Pushed ${review.branch}` : "Push failed", result.ok ? "info" : "error");
      openDrawer(`Push · ${name}`, el("pre", {class: "plain"}, result.output || ""));
    } catch (error) { toast(error.message, "error"); push.disabled = false; }
  }}, `Push ${commitsWord(ahead)} to ${target.label}`);
  // Push only what there is to push, and say where it goes (multigr8-tpo).
  const pushNote = !remote ? "No remote to push to."
    : ahead === 0 ? `Nothing to push: ${target.label} has every commit.`
    : `Push sends ${commitsWord(ahead)} to ${target.label} on ${target.where}.`;
  const base = (review.base || "").split(" ");
  openDrawer(`Review · ${name}`, [
    el("p", {class: "muted"}, `Branch ${review.branch || "?"}, compared with ${base[0] || "?"} at ${(base[1] || "").slice(0, 10)}`),
    el("p", {class: "push-note"}, pushNote +
       (uncommitted ? ` ${uncommitted} uncommitted change${uncommitted === 1 ? "" : "s"} stay in the workspace until committed.` : "")),
    ...section("Status", review.status),
    ...section("Commits", review.log),
    ...section("Untracked", review.untracked),
    ...section("Files", review.diff),
    el("h3", {}, "Changes"),
    review.patch && review.patch.trim() ? diffView(review.patch) : el("p", {class: "muted"}, "No changes."),
  ], remote && ahead > 0 ? [push] : []);
}

// A session's timeline: its states, tool calls, hook reports, approvals and network
// flows, in order, newest at the bottom (multigr8-3wz.3).
async function showTimeline(name, all = false, into = null) {
  const openDrawer = (...a) => openPanel(into, ...a);
  const title = `Timeline · ${titleOf(app.sessions.get(name) || {name})}`;
  openDrawer(title, el("p", {}, "Loading…"));
  const events = await api("GET", `/api/sessions/${encodeURIComponent(name)}/timeline`);
  if (!events.length) { openDrawer(title, el("p", {class: "muted"}, "Nothing has happened yet.")); return; }
  const time = (iso) => (iso || "").replace(/^\d{4}-\d\d-\d\dT/, "").replace(/(\.\d+)?Z$/, "");
  // Lifecycle, exits, tools and refusals; traffic that went through on request (multigr8-ab7).
  const routine = events.filter((e) => e.routine).length;
  const toggle = routine ? [el("button", {class: "timeline-routine", onclick: () => showTimeline(name, !all, into)},
                               all ? "Hide routine network traffic" : `Show routine network traffic (${routine})`)] : [];
  // A network event says the decision and the outcome apart, and repeats in a row are
  // one line, their events on expansion (multigr8-dmy.7).
  const shown = [];
  for (const e of events.filter((e) => all || !e.routine)) {
    const key = e.kind === "network" && e.flow ? [flowWhere(e.flow), flowDecision(e.flow).key, flowOutcome(e.flow).key, e.flow.status || ""].join("|") : null;
    const last = shown.at(-1);
    if (key && last?.key === key) last.flows.push(e.flow); else shown.push({...e, key, flows: e.flow ? [e.flow] : []});
  }
  openDrawer(title, el("ol", {class: "timeline"},
    ...shown.map((e) => el("li", {class: `timeline-${e.kind}${e.flow ? ` decision-${flowDecision(e.flow).key}` : ""}`},
      el("time", {datetime: e.time}, time(e.time)),
      el("span", {class: "timeline-kind"}, e.kind),
      ...(e.flow
        ? [el("span", {class: "timeline-text"}, `${flowWhere(e.flow)}: `,
              el("span", {class: "flow-decision"}, flowDecision(e.flow).text), " · ",
              el("span", {class: "flow-outcome"}, flowOutcome(e.flow).text),
              e.flows.length > 1 ? el("span", {class: "flow-count"}, ` ×${e.flows.length}`) : ""),
           ...(e.flows.length > 1 ? [el("details", {class: "timeline-raw"}, el("summary", {}, `${e.flows.length} events, ${time(e.flows[0].time)} to ${time(e.flows.at(-1).time)}`),
                                       el("ol", {class: "flow-events"}, ...e.flows.map(rawFlow)))] : [])]
        : [el("span", {class: "timeline-text"}, e.text)]),
      // A finished turn's snapshot: start a new session from there (multigr8-uuz.6).
      ...(e.kind === "snapshot" ? [el("button", {class: "rewind", "data-snapshot": e.text,
                                                  onclick: () => rewindSession(name, e.text)}, "Rewind here")] : []),
      // What its agent handed over (multigr8-cub): a download, and an image shown.
      ...(["file", "image"].includes(e.kind) && e.ref ? [sharedLinks(name, e)] : [])))), toggle);
  const list = $("#drawer-body .timeline");
  if (list) list.lastElementChild?.scrollIntoView({block: "end"});
}

function sharedLinks(name, e) {
  const url = `/api/sessions/${encodeURIComponent(name)}/shared/${encodeURIComponent(e.ref)}`;
  const download = el("a", {class: "shared-download", href: url, download: ""}, "Download");
  if (e.kind !== "image") return el("div", {class: "shared"}, download);
  const image = el("img", {class: "shared-image", src: `${url}/view`, alt: e.text, loading: "lazy"});
  image.addEventListener("error", () => image.replaceWith(el("span", {class: "muted"}, " (not an image it can show)")));
  return el("div", {class: "shared"}, el("a", {href: `${url}/view`, target: "_blank", rel: "noopener"}, image), download);
}

// What gr8s decided about a flow, and what came of it, told apart (multigr8-dmy.7): a
// policy denial is not an authentication failure.
function flowDecision(f) {
  const verdict = (f.verdict || "").toUpperCase();
  if (["FORWARDED", "ALLOWED", "AUDIT"].includes(verdict)) return {key: "allowed", text: verdict === "AUDIT" ? "allowed (audit only)" : "allowed"};
  if (["DROPPED", "DENIED", "REFUSED"].includes(verdict)) return {key: "denied", text: f.reason ? `denied: ${f.reason}` : "denied by policy"};
  if (verdict === "PENDING") return {key: "held", text: "held for your approval"};
  return {key: "unknown", text: verdict ? verdict.toLowerCase() : "not recorded"};
}
const httpWords = {200: "OK", 201: "Created", 204: "No Content", 301: "Moved", 302: "Found", 304: "Not Modified",
                   400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict",
                   429: "Too Many Requests", 500: "Server Error", 502: "Bad Gateway", 503: "Unavailable", 504: "Gateway Timeout"};
function flowOutcome(f) {
  if (flowDecision(f).key === "denied") return {key: "not-sent", text: "not sent"};
  if (f.status) {
    const words = `${f.status}${httpWords[f.status] ? ` ${httpWords[f.status]}` : ""}`;
    if (f.status === 401) return {key: "auth", text: `${words}: authentication failed`};
    if (f.status === 403) return {key: "forbidden", text: `${words}: the server refused it`};
    if (f.status >= 400) return {key: "error", text: words};
    return {key: "ok", text: words};
  }
  if (f.type || f.protocol) return {key: "packet", text: [f.direction, f.protocol || f.type].filter(Boolean).join(" ") || "a packet"};
  return {key: "unknown", text: "no answer recorded"};
}
function flowWhere(f) {
  return f.host || (f.address ? `${f.address.includes(":") ? `[${f.address}]` : f.address}${f.port ? `:${f.port}` : ""}` : "an unnamed peer");
}
// Repeats grouped by where, decision and outcome, the latest first.
function flowGroups(flows) {
  const groups = new Map();
  for (const f of flows) {
    const key = [flowWhere(f), flowDecision(f).key, flowOutcome(f).key, f.status || ""].join("|");
    const g = groups.get(key) || {where: flowWhere(f), decision: flowDecision(f), outcome: flowOutcome(f), flows: []};
    g.flows.push(f);
    groups.set(key, g);
  }
  for (const g of groups.values()) g.flows.sort((a, b) => (a.time || "").localeCompare(b.time || ""));
  return [...groups.values()].sort((a, b) => (b.flows.at(-1).time || "").localeCompare(a.flows.at(-1).time || ""));
}
const clockTime = (iso) => (iso || "").replace(/^\d{4}-\d\d-\d\dT/, "").replace(/(\.\d+)?Z$/, "");
function rawFlow(f) {
  return el("li", {}, el("time", {datetime: f.time}, clockTime(f.time)), " ",
            [f.verdict, f.method, f.path, f.status, f.address && `${f.address}${f.port ? `:${f.port}` : ""}`, f.protocol, f.direction, f.program, f.reason]
              .filter((x) => x !== null && x !== undefined && x !== "").join(" · "));
}

async function showNetwork(name, into = null) {
  const openDrawer = (...a) => openPanel(into, ...a);
  const title = `Network · ${titleOf(app.sessions.get(name) || {name})}`;
  openDrawer(title, el("p", {}, "Loading…"));
  const flows = await api("GET", `/api/sessions/${encodeURIComponent(name)}/history`);
  if (!flows.length) {
    openDrawer(title, el("p", {class: "muted"},
      app.config?.egress === "gr8s" ? "No network activity recorded yet." :
        "multigr8 records network history when it fences sessions with gr8s (MULTIGR8_EGRESS=gr8s)."));
    return;
  }
  // One row per where, decision and outcome; its events on expansion (multigr8-dmy.7).
  const groups = flowGroups(flows);
  openDrawer(title, el("table", {class: "flows grouped"},
    el("thead", {}, el("tr", {}, ...["Where", "Decision", "Outcome", "Times", "Last"].map((h) => el("th", {}, h)))),
    ...groups.map((g) => el("tbody", {class: `flow-group decision-${g.decision.key} outcome-${g.outcome.key}`},
      el("tr", {},
        el("td", {}, g.where),
        el("td", {class: "flow-decision"}, g.decision.text),
        el("td", {class: "flow-outcome"}, g.outcome.text),
        el("td", {class: "flow-count"}, String(g.flows.length)),
        el("td", {}, clockTime(g.flows.at(-1).time))),
      el("tr", {class: "flow-raw"}, el("td", {colspan: "5"},
        el("details", {}, el("summary", {}, g.flows.length === 1 ? "The event" : `The ${g.flows.length} events, ${clockTime(g.flows[0].time)} to ${clockTime(g.flows.at(-1).time)}`),
          el("ol", {class: "flow-events"}, ...g.flows.map(rawFlow)))))))));
}

// ---------------------------------------------------------------- new session

function openNewDialog() {
  $("#new-error").textContent = "";
  $("#new-form").reset();
  $("#new-advanced").open = false;
  fillProjectSelect();
  $("#new-dialog").showModal();
  updateHostsHelp();
  updateAdvancedSummary();
}

// What the Advanced settings will be, said while they are closed (multigr8-5l4).
function updateAdvancedSummary() {
  const f = $("#new-form").elements;
  const project = f.project.value;
  const at = f.startAt.value ? new Date(f.startAt.value) : null;
  const hosts = f.hosts.value.split(/[\s,]+/).filter(Boolean).length;
  const parts = [
    project ? `in ${project}` : "the repository's project",
    // With no new branch, the session works on the one it cloned (multigr8-clone).
    f.branch.value ? `new branch ${f.branch.value} from ${f.base.value || "the default branch"}`
                   : `on ${f.base.value || "the default branch"}`,
    `${f.size.value || "standard"} size`,
    f.image.value ? `image ${f.image.value}` : "default image",
    at && !isNaN(at) ? `starts ${at.toLocaleString([], {month: "short", day: "numeric", hour: "2-digit", minute: "2-digit"})}` : "starts now",
    ...(hosts ? [`${hosts} extra host${hosts === 1 ? "" : "s"}`] : []),
  ];
  $("#advanced-summary").textContent = `· ${parts.join(", ")}`;
  // Beside Start: what will start, and where, resolved (multigr8-dmy.10).
  const repo = repoShort(f.repo.value);
  const held = project ? app.projects.get(project)
    : [...app.projects.values()].find((p) => repo && repoShort(p.repo) === repo);
  $("#new-preflight").textContent = [
    `${agentNames[f.agent.value] || f.agent.value || "An agent"} on ${repo || "no repository"}`,
    held ? `project ${held.title || held.name}` : repo ? "a new project for it" : null,
    parts[1], parts[4]].filter(Boolean).join(" · ");
}

// Projects (multigr8-kdw.1): a session works in the one chosen, else its repository's.
function fillProjectSelect() {
  const open = [...app.projects.values()].filter((p) => !p.archived && !p.deleting)
    .sort((a, b) => (a.title || a.name).localeCompare(b.title || b.name));
  $("#project-select").replaceChildren(
    el("option", {value: ""}, "The repository's, if any"),
    ...open.map((p) => el("option", {value: p.name}, p.title && p.title !== p.name ? `${p.title} (${p.name})` : p.name)));
  const viewing = app.selection.kind === "project" ? app.selection.key : "";
  $("#project-select").value = open.some((p) => p.name === viewing) ? viewing : "";
  fillRepoFromProject();
}

function fillRepoFromProject() {
  const project = app.projects.get($("#project-select").value);
  const repo = $("#new-form").elements.repo;
  if (project?.repo && !repo.value) repo.value = project.repo;
}

function updateHostsHelp() {
  const agent = app.config?.agents.find((a) => a.name === $("#agent-select").value);
  $("#hosts-help").textContent = app.config?.egress === "gr8s"
    ? `Already allowed: ${[...(agent?.hosts || []), "the repository's host"].join(", ")}. Add what the project's build needs.`
    : "Hosts are enforced only when multigr8 runs with gr8s egress.";
}

async function createSession(form) {
  const data = Object.fromEntries(new FormData(form));
  data.hosts = (data.hosts || "").split(/[\s,]+/).filter(Boolean);
  // A local time from the form, sent as UTC.
  data.startAt = data.startAt ? new Date(data.startAt).toISOString().replace(/\.\d+Z$/, "Z") : "";
  if (data.size === "standard") data.size = "";
  $("#create-button").disabled = true;
  try {
    const {name} = await api("POST", "/api/sessions", data);
    $("#new-dialog").close();
    toast(`Created ${name}`);
    openInPane(name);
  } catch (error) {
    $("#new-error").textContent = error.message;
    // An error about a setting under Advanced must be seen beside it.
    if (/branch|image|size|project|host|start/i.test(error.message)) $("#new-advanced").open = true;
  } finally {
    $("#create-button").disabled = false;
  }
}

// ---------------------------------------------------------------- new mission

// The New mission dialog (multigr8-bl1.6): a brief, a strategy and its items, from
// pasted lines, pasted bd list --json, or a repository's GitHub issues; a preview of
// the sessions it will make; and the Mission, whose controller makes them.
function missionItems() {
  const text = $("#mission-items").value.trim();
  if (text.startsWith("[")) {
    // bd list --json: each issue as "ID title".
    try {
      return JSON.parse(text).filter((issue) => issue && issue.title)
        .map((issue) => `${issue.id ? issue.id + " " : ""}${issue.title}`);
    } catch (_) { /* not JSON after all: lines */ }
  }
  return text.split("\n").map((line) => line.trim()).filter(Boolean);
}

function missionPlan() {
  const form = $("#mission-form");
  const strategy = form.strategy.value;
  const brief = form.brief.value.trim();
  if (strategy === "parallel" || strategy === "backlog") return missionItems();
  if (strategy === "bestOf") {
    const n = Math.max(1, Math.min(20, Number(form.n.value) || 1));
    return Array.from({length: n}, (_, i) => `${brief || "The brief"} (take ${i + 1})`);
  }
  return [brief || "The brief"];
}

const strategyHelp = {
  parallel: "Each item becomes a session, told the brief and its item.",
  backlog: "Items are worked a few at a time; a failed item is retried once, then parked.",
  bestOf: "The same brief goes to several sessions; compare their results and keep one.",
  pipeline: "One session plans the work as steps; then each step becomes a session.",
  solo: "One session works the brief.",
};
function updateMissionDialog() {
  const form = $("#mission-form");
  const strategy = $("#mission-strategy").value;
  $("#mission-n-label").hidden = strategy !== "bestOf";
  const listed = strategy === "parallel" || strategy === "backlog";
  $("#mission-items-label").hidden = !listed;
  $("#mission-github").hidden = !listed;
  $("#mission-strategy-help").textContent = strategyHelp[strategy] || "";
  // Each section says what it is set to while closed (multigr8-dmy.10).
  const f = form.elements;
  $("#mission-running-summary").textContent = `· ${[f.maxRunning.value ? `up to ${f.maxRunning.value} at once` : "no limit at once",
    Number(f.priority.value) ? `priority ${f.priority.value}` : "normal priority",
    f.usageCeiling.value ? `waits at ${f.usageCeiling.value}% usage` : "the GUI's usage ceiling"].join(", ")}`;
  $("#mission-schedule-summary").textContent = `· ${f.schedule.value ? `runs at ${f.schedule.value} UTC` : "runs once, now"}`;
  const hosts = f.hosts.value.split(/[\s,]+/).filter(Boolean).length;
  $("#mission-environment-summary").textContent = `· ${[`${f.size.value || "standard"} size`, f.image.value ? `image ${f.image.value}` : "default image",
    hosts ? `${hosts} extra host${hosts === 1 ? "" : "s"}` : null].filter(Boolean).join(", ")}`;
  const plan = missionPlan();
  const shown = plan.slice(0, 50);
  // Before launching: how many sessions, how many at once, which agent, where.
  const atOnce = Number(f.maxRunning.value) || (strategy === "backlog" ? 2 : 0);
  const headline = strategy === "pipeline"
    ? `A plan first · then a session per step · ${agentNames[f.agent.value] || f.agent.value} · ${repoShort(f.repo.value) || "no repository"}`
    : [`${plan.length} session${plan.length === 1 ? "" : "s"}`, atOnce && plan.length > atOnce ? `up to ${atOnce} running` : null,
       agentNames[f.agent.value] || f.agent.value, repoShort(f.repo.value) || "no repository"].filter(Boolean).join(" · ");
  $("#mission-preview").replaceChildren(
    el("p", {class: "preview-headline"}, plan.length ? headline : "No items yet."),
    el("ol", {}, ...shown.map((title) => el("li", {}, title))),
    ...(plan.length > shown.length ? [el("span", {}, `…and ${plan.length - shown.length} more`)] : []));
}

function openMissionDialog() {
  $("#mission-error").textContent = "";
  $("#mission-form").reset();
  $("#mission-agent").replaceChildren(...app.config.agents.map((a) => el("option", {value: a.name}, a.name)));
  $("#mission-size").replaceChildren(...(app.config.sizes || ["standard"]).map((size) => el("option", {value: size}, size)));
  updateMissionDialog();
  $("#mission-form").usageCeiling.placeholder = String(app.config.usageCeiling ?? 90);
  $("#mission-form").usageCeiling.max = String(app.config.usageCeiling ?? 100);
  $("#mission-create").disabled = false;
  $("#mission-dialog").showModal();
  // Without the Mission resource, say what to install rather than fail on Create (multigr8-4h5).
  api("GET", "/api/missions/status").then((status) => {
    if (!status.on) { $("#mission-error").textContent = status.hint; $("#mission-create").disabled = true; }
  }).catch(() => {});
}

async function fetchGitHubItems() {
  const form = $("#mission-form");
  const query = new URLSearchParams({repo: form.ghRepo.value.trim(), label: form.ghLabel.value.trim()});
  $("#mission-error").textContent = "";
  try {
    const items = await api("GET", `/api/github-issues?${query}`);
    $("#mission-items").value = items.join("\n");
    updateMissionDialog();
  } catch (error) {
    $("#mission-error").textContent = error.message;
  }
}

async function createMission() {
  const form = $("#mission-form");
  const data = {
    brief: form.brief.value.trim(), strategy: form.strategy.value, agent: form.agent.value,
    repo: form.repo.value.trim(), size: form.size.value === "standard" ? "" : form.size.value,
    hosts: form.hosts.value.split(/[\s,]+/).filter(Boolean),
  };
  if (form.image.value.trim()) data.image = form.image.value.trim();
  if (data.strategy === "parallel" || data.strategy === "backlog") data.items = missionItems();
  if (data.strategy === "bestOf") data.n = Number(form.n.value);
  // A backlog's "at most running" is how many it works on at once.
  if (data.strategy === "backlog") data.parallel = Number(form.maxRunning.value) || 2;
  else if (form.maxRunning.value) data.maxRunning = Number(form.maxRunning.value);
  if (Number(form.priority.value)) data.priority = Number(form.priority.value);
  if (form.schedule.value.trim()) data.schedule = form.schedule.value.trim();
  if (Number(form.usageCeiling.value) > 0) data.usageCeiling = Number(form.usageCeiling.value);
  $("#mission-create").disabled = true;
  try {
    const {name} = await api("POST", "/api/missions", data);
    $("#mission-dialog").close();
    toast(`Created mission ${name}`);
    select({kind: "mission", key: name});
  } catch (error) {
    $("#mission-error").textContent = error.message;
  } finally {
    $("#mission-create").disabled = false;
  }
}

function followMissionDialog() {
  $("#new-mission").addEventListener("click", openMissionDialog);
  $("#mission-form").addEventListener("input", updateMissionDialog);
  $("#mission-github-fetch").addEventListener("click", fetchGitHubItems);
  $("#mission-form").addEventListener("submit", (event) => {
    if (event.submitter?.value === "create") { event.preventDefault(); createMission(); }
  });
}

// ---------------------------------------------------------------- events

function applySession(session) {
  const before = app.sessions.get(session.name);
  if (before && session.sharedLatest && session.sharedLatest !== before.sharedLatest) {
    toast(`${titleOf(session)} handed you a file`, "info", {label: "Show", run: () => openOnTab(session.name, "activity")});
  }
  if (!before || before.state !== session.state || before.mission !== session.mission) rail.order = null;
  app.sessions.set(session.name, session);
  for (const pane of app.panes) if (pane.name === session.name) renderPane(pane);
}

function followEvents() {
  const events = new EventSource("/api/events");
  events.addEventListener("open", () => {
    app.connection = "live";
    $("#connection").textContent = "live"; $("#connection").className = "connection live";
  });
  events.addEventListener("error", () => {
    app.connection = "reconnecting";
    $("#connection").textContent = "reconnecting…"; $("#connection").className = "connection";
    scheduleRail();
  });
  events.addEventListener("sessions", (event) => {
    app.loaded = true;
    app.sessions.clear();
    for (const session of JSON.parse(event.data)) app.sessions.set(session.name, session);
    rail.order = null;
    app.panes.forEach(renderPane);
    scheduleRail();
  });
  events.addEventListener("session", (event) => { applySession(JSON.parse(event.data)); scheduleRail(); });
  events.addEventListener("removed", (event) => {
    const {name} = JSON.parse(event.data);
    app.sessions.delete(name);
    rail.order = null;
    app.panes.filter((p) => p.name === name).forEach(renderPane);
    scheduleRail();
  });
  events.addEventListener("missions", (event) => {
    app.missions = new Map(JSON.parse(event.data).map((m) => [m.name, m]));
    scheduleRail();
  });
  events.addEventListener("mission", (event) => {
    const mission = JSON.parse(event.data);
    app.missions.set(mission.name, mission);
    scheduleRail();
  });
  // Projects (multigr8-kdw.1), live, so one with no sessions yet is listed too.
  events.addEventListener("projects", (event) => {
    app.projects = new Map(JSON.parse(event.data).map((p) => [p.name, p]));
    scheduleRail();
  });
  events.addEventListener("project", (event) => {
    const p = JSON.parse(event.data);
    app.projects.set(p.name, p);
    scheduleRail();
  });
  events.addEventListener("project-removed", (event) => {
    app.projects.delete(JSON.parse(event.data).name);
    scheduleRail();
  });
  events.addEventListener("mission-removed", (event) => {
    app.missions.delete(JSON.parse(event.data).name);
    scheduleRail();
  });
  events.addEventListener("usage", (event) => { app.usage = JSON.parse(event.data); renderUsage(); });
  // A login session's login, kept by itself once the agent logged in (multigr8-ark).
  events.addEventListener("login-saved", (event) => {
    const {agent, session} = JSON.parse(event.data);
    toast(`Stored ${agent}'s login: every new ${agent} session starts logged in`, "info", {label: "Delete the login session",
      run: () => act(session, "DELETE", "", null, `Deleted ${session}`)});
  });
  events.addEventListener("notify", (event) => {
    const note = JSON.parse(event.data);
    sessionNotice(note);
    if (document.hidden && "Notification" in window && Notification.permission === "granted") {
      const notification = new Notification(note.title, {body: note.body, tag: note.name || "health", icon: "/static/icon.svg"});
      // An alert about the GUI itself has no session: it opens the health page.
      notification.onclick = () => { window.focus(); note.name ? openInPane(note.name) : showHealth(); };
    }
  });
}

// ---------------------------------------------------------------- start

async function main() {
  app.config = await api("GET", "/api/config");
  $("#agent-select").replaceChildren(...app.config.agents.map((a) =>
    el("option", {value: a.name}, `${a.name} — ${a.description}`)));
  $("#agent-select").addEventListener("change", updateHostsHelp);
  $("#size-select").replaceChildren(...(app.config.sizes || ["standard"]).map((size) =>
    el("option", {value: size}, size)));

  for (const button of document.querySelectorAll(".layout button")) {
    button.addEventListener("click", () => setLayout(Number(button.dataset.layout)));
  }
  $("#new-session").addEventListener("click", openNewDialog);
  $("#project-select").addEventListener("change", fillRepoFromProject);
  $("#new-form").addEventListener("input", updateAdvancedSummary);
  $("#new-form").addEventListener("change", updateAdvancedSummary);
  $("#new-form").addEventListener("submit", (event) => {
    if (event.submitter?.value === "create") { event.preventDefault(); createSession(event.target); }
  });
  $("#drawer-close").addEventListener("click", () => $("#drawer").close());
  $("#rail-toggle").addEventListener("click", () => document.body.classList.toggle("rail-open"));
  $("#notify-toggle").addEventListener("click", async () => {
    if (!("Notification" in window)) { toast("This browser has no notifications."); return; }
    const permission = await Notification.requestPermission();
    if (permission !== "granted") { toast("Notifications are off."); return; }
    toast((await subscribePush()) ? "Notifications on for this browser, even with multigr8 closed."
                                  : "Notifications on for this browser while multigr8 is open.");
  });
  window.addEventListener("resize", fitAll);

  let saved = null;
  try { saved = JSON.parse(localStorage.getItem("multigr8.layout") || "null"); } catch (_) { /* none */ }
  applySplit(recall("multigr8.split", 0.5));
  const narrow = window.matchMedia("(max-width: 700px)").matches;
  setLayout(narrow ? 1 : saved?.layout || 1);
  app.selection = recall("multigr8.selection", app.selection);
  app.pins = new Set(recall("multigr8.pins", []));
  app.collapsed = new Set(recall("multigr8.collapsed", []));
  app.savedViews = recall("multigr8.views", []);
  // A phone opens on what needs you, unless the link names a session.
  if (window.matchMedia("(max-width: 700px)").matches && !location.hash.slice(1)) app.selection = {kind: "inbox"};
  for (const tab of document.querySelectorAll("[data-quick]")) {
    tab.addEventListener("click", () => select(tab.dataset.quick === "inbox" ? {kind: "inbox"} : {kind: "view", key: "all"}));
  }
  followNavigator();
  followMissionDialog();
  followRail();
  followPeek();
  followPalette();
  document.addEventListener("keydown", inboxKeys);
  $("#compare").addEventListener("click", () => showCompare(app.selection.key));
  $("#capacity").addEventListener("click", showCapacity);
  $("#settings").addEventListener("click", showSettings);
  $("#palette-button").addEventListener("click", openPalette);
  $("#health").addEventListener("click", showHealth);
  $("#list-head").addEventListener("click", () => { if ($("#list-head").textContent.includes("≈$")) showSpend(); });
  $("#select-all").addEventListener("click", () => { for (const name of railOrder()) app.marked.add(name); scheduleRail(); });
  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && app.marked.size && !event.target.closest("input, textarea, .xterm, dialog")) {
      app.marked.clear();
      scheduleRail();
    }
  });
  $("#view-toggle").addEventListener("click", () => showView("panes"));
  $("#show-overview").addEventListener("click", () => showView("wall"));
  for (const button of document.querySelectorAll("[data-main]")) button.addEventListener("click", () => goMain(button.dataset.main));
  followMenus();
  showView("wall");
  followEvents();
  // A terminal measures its font when it opens: have IBM Plex Mono by then, or give up
  // waiting after a moment and use the fallback.
  await Promise.race([document.fonts?.load?.('13px "IBM Plex Mono"'), new Promise((r) => setTimeout(r, 1500))]).catch(() => {});
  const initial = location.hash.slice(1) ? [location.hash.slice(1)] : (saved?.panes || []);
  for (const name of initial.slice(0, app.layout)) openInPane(name);
}

window.addEventListener("load", () => main().catch((error) => toast(error.message, "error")));

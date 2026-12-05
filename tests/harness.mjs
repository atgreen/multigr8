// What the tests that run without a cluster share: a GUI from source against
// tests/fake-kube.mjs, and headless Chrome driven over the DevTools protocol.
import {spawn} from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import {fileURLToPath} from "node:url";
import {startFakeKube} from "./fake-kube.mjs";

export const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export async function freePort() {
  return new Promise((resolve) => {
    const server = net.createServer().listen(0, "127.0.0.1", () => {
      const {port} = server.address();
      server.close(() => resolve(port));
    });
  });
}

export async function until(test, seconds, every = 250) {
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await sleep(every)) {
    try { if (await test()) return true; } catch {}
  }
  return false;
}

/** A fake API holding SESSIONS sessions (RUNNING of them running) and a GUI on it,
    with its hook port given to sessions as an install does. Resolves once the GUI
    lists every session. stop() ends both and removes their files. */
export async function startGuiOnFake({sessions, running = sessions, missions = 0, nodes = null, repos = 17, password = null, env = {},
                                      missionsInstalled = true, codex = [], listed = sessions}) {
  const fake = await startFakeKube({sessions, running, missions, nodes, repos, missionsInstalled, codex});
  const work = fs.mkdtempSync(path.join(os.tmpdir(), "multigr8-test-"));
  const kubeconfig = path.join(work, "kubeconfig");
  fs.writeFileSync(kubeconfig, JSON.stringify({
    apiVersion: "v1", kind: "Config", "current-context": "fake",
    clusters: [{name: "fake", cluster: {server: fake.url}}],
    users: [{name: "fake", user: {token: "fake"}}],
    contexts: [{name: "fake", context: {cluster: "fake", user: "fake", namespace: fake.namespace}}],
  }));
  const port = await freePort();
  const hookPort = await freePort();
  const gui = spawn(path.join(root, "scripts/lisp"),
    ["--eval", "(require :asdf)", "--eval", "(asdf:load-system :multigr8)", "--eval", "(multigr8:main)"],
    {env: {...process.env, KUBECONFIG: kubeconfig, MULTIGR8_ADDRESS: "127.0.0.1",
           // With a password, the GUI asks for it, as an install does.
           ...(password ? {MULTIGR8_PASSWORD_HASH: passwordHash(password)} : {MULTIGR8_NO_LOGIN: "1"}),
           MULTIGR8_PORT: String(port), MULTIGR8_HOOK_PORT: String(hookPort), MULTIGR8_EGRESS: "none",
           // As an install has: sessions can reach the GUI, so it polls none of them.
           MULTIGR8_HOOK_URL: `http://127.0.0.1:${hookPort}`,
           MULTIGR8_NAMESPACE: fake.namespace, MULTIGR8_DATA: path.join(work, "data"), ...env},
     stdio: ["ignore", "pipe", "pipe"]});
  const it = {
    fake, gui, work,
    base: `http://127.0.0.1:${port}`,
    hooks: `http://127.0.0.1:${hookPort}`,
    log: "",
    warnings: [],
    stop() {
      gui.kill();
      fake.close();
      fs.rmSync(work, {recursive: true, force: true});
    },
  };
  for (const stream of [gui.stdout, gui.stderr]) {
    stream.on("data", (d) => {
      it.log = (it.log + d).slice(-4000);
      for (const line of String(d).split("\n")) if (/ warn /.test(line)) it.warnings.push(line);
    });
  }
  process.on("exit", () => it.stop());
  const loaded = await until(async () => {
    if (password) return (await fetch(`${it.base}/healthz`)).ok;
    const response = await fetch(`${it.base}/api/sessions`);
    return response.ok && (await response.json()).length === listed;
  }, 600);
  if (!loaded) throw new Error(`the GUI never listed ${listed} sessions; its log ends:\n${it.log}`);
  return it;
}

/** Headless Chrome with one page, or NIL when no Chrome is installed. evaluate()
    runs an expression in the page and returns its value; newDocument() runs a
    script in every page before the page's own. */
export async function openChrome(work) {
  const binary = ["google-chrome", "chromium", "chromium-browser"].find((b) =>
    process.env.PATH.split(":").some((d) => fs.existsSync(path.join(d, b))));
  if (!binary) return null;
  const debugPort = await freePort();
  const chrome = spawn(binary, ["--headless=new", `--remote-debugging-port=${debugPort}`,
    `--user-data-dir=${path.join(work, "chrome")}`, "--window-size=1400,900", "about:blank"], {stdio: "ignore"});
  process.on("exit", () => chrome.kill());
  let targets;
  await until(async () => (targets = await (await fetch(`http://127.0.0.1:${debugPort}/json`)).json()), 20);
  const ws = new WebSocket(targets.find((t) => t.type === "page").webSocketDebuggerUrl);
  await new Promise((r) => { ws.onopen = r; });
  let id = 0;
  const waiting = new Map();
  ws.onmessage = (e) => {
    const m = JSON.parse(e.data);
    if (waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); }
  };
  const cdp = (method, params = {}) => new Promise((r) => {
    waiting.set(++id, r);
    ws.send(JSON.stringify({id, method, params}));
  });
  return {
    cdp,
    evaluate: async (expression) =>
      (await cdp("Runtime.evaluate", {expression, awaitPromise: true, returnByValue: true})).result.result?.value,
    // Chrome runs these only with its Page domain on.
    newDocument: async (source) => {
      await cdp("Page.enable");
      return cdp("Page.addScriptToEvaluateOnNewDocument", {source});
    },
    close() { ws.close(); chrome.kill(); },
  };
}

/** PASSWORD as MULTIGR8_PASSWORD_HASH holds it (auth.lisp hash-password), cheaply. */
export function passwordHash(password, iterations = 1000) {
  const salt = crypto.randomBytes(16);
  const hash = crypto.pbkdf2Sync(password, salt, iterations, 32, "sha256");
  return `pbkdf2-sha256$${iterations}$${salt.toString("base64url")}$${hash.toString("base64url")}`;
}

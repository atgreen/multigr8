// Hosts every session may reach (multigr8-1aj): an approval's Allow everywhere keeps
// the host in the cluster, for every session, and answers it wherever it is asked,
// a wildcard every name under it (multigr8-1aj.1); Settings › Network edits the
// list. A restarted GUI, whose flow watch replays old requests, asks again about
// none it already answered.
//
//   node tests/hosts.mjs
//
// A GUI on the fake API, whose flow stream stands in for gr8s's, in headless Chrome.
import {openChrome, sleep, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2, env: {MULTIGR8_EGRESS: "gr8s"}});
check(await until(() => it.fake.flow({}) > 0, 15, 200), "the GUI follows the flow stream");
const now = () => new Date().toISOString();
const approvals = async (name) => (await (await fetch(`${it.base}/api/sessions`)).json())
  .find((s) => s.name === name)?.approvals?.map((a) => a.host) || [];

// Both sessions ask for the same host; one Allow everywhere answers both.
for (const pod of ["s-load-0000", "s-load-0001"]) it.fake.flow({pod, verdict: "PENDING", time: now(), l7: {host: "proxy.golang.org"}});
check(await until(async () => (await approvals("s-load-0001")).includes("proxy.golang.org"), 5), "both sessions ask");

const chrome = await openChrome(it.work);
if (!chrome) { console.log("SKIP: no Chrome"); process.exit(0); }
const {cdp, evaluate} = chrome;
await cdp("Page.navigate", {url: it.base + "/"});
await until(async () => (await evaluate("app.sessions.size")) === 2, 30);
await evaluate(`openInPane("s-load-0000"); true`);
check(await until(async () => await evaluate(`[...document.querySelectorAll(".approval button")].some((b) => b.textContent === "Allow everywhere")`), 5),
      "an approval offers Allow everywhere");
await evaluate(`[...document.querySelectorAll(".approval button")].find((b) => b.textContent === "Allow everywhere").click(); true`);
check(await until(async () => (await approvals("s-load-0000")).length === 0 && (await approvals("s-load-0001")).length === 0, 5),
      "it answers every session that asked");
const configMap = `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/configmaps/multigr8-hosts`;
check(await until(async () => {
  const r = await fetch(configMap);
  return r.ok && (await r.json()).data?.allowed?.includes("proxy.golang.org");
}, 5), "and is kept in the cluster");

// Asked again, by either, it is no question.
it.fake.flow({pod: "s-load-0001", verdict: "PENDING", time: now(), l7: {host: "proxy.golang.org"}});
await sleep(800);
check((await approvals("s-load-0001")).length === 0, "a host allowed everywhere asks nothing");

// A replayed old request is no question either; a new one is.
it.fake.flow({pod: "s-load-0001", verdict: "PENDING", time: new Date(Date.now() - 3600e3).toISOString(), l7: {host: "old.example"}});
it.fake.flow({pod: "s-load-0001", verdict: "PENDING", time: now(), l7: {host: "new.example"}});
check(await until(async () => (await approvals("s-load-0001")).includes("new.example"), 5), "a new request asks");
check(!(await approvals("s-load-0001")).includes("old.example"), "an hour-old one, replayed, doesn't");

// A wildcard: the card offers *.blob.core.windows.net; allowed everywhere, it answers
// every name under it, here and in the other session (multigr8-1aj.1).
const blob = (n) => `productionresultssa${n}.blob.core.windows.net`;
it.fake.flow({pod: "s-load-0000", verdict: "PENDING", time: now(), l7: {host: blob(1)}});
it.fake.flow({pod: "s-load-0001", verdict: "PENDING", time: now(), l7: {host: blob(3)}});
check(await until(async () => (await approvals("s-load-0001")).includes(blob(3)), 5), "two names under one domain ask");
check(await until(async () => (await evaluate(`$(".approval label")?.textContent || ""`)).includes("*.blob.core.windows.net"), 5),
      "the card offers all of *.blob.core.windows.net");
await evaluate(`$(".approval .approval-wildcard").checked = true;
  [...document.querySelectorAll(".approval button")].find((b) => b.textContent === "Allow everywhere").click(); true`);
check(await until(async () => !(await approvals("s-load-0000")).includes(blob(1)) && !(await approvals("s-load-0001")).includes(blob(3)), 5),
      "allowing it everywhere answers both");
check((await (await fetch(`${it.base}/api/hosts`)).json()).hosts.includes("*.blob.core.windows.net"), "and keeps the wildcard");
it.fake.flow({pod: "s-load-0001", verdict: "PENDING", time: now(), l7: {host: blob(30)}});
await sleep(800);
check(!(await approvals("s-load-0001")).includes(blob(30)), "a later name under it asks nothing");

// Settings › Network edits the list.
await evaluate(`showHosts(); true`);
check(await until(async () => (await evaluate(`$(".hosts-list")?.value`)) === "proxy.golang.org\n*.blob.core.windows.net", 5), "Settings › Network lists them");
await evaluate(`$(".hosts-list").value = "proxy.golang.org\\npypi.org"; $(".hosts-form button").click(); true`);
check(await until(async () => (await (await fetch(`${it.base}/api/hosts`)).json()).hosts.join(",") === "proxy.golang.org,pypi.org", 5),
      "and saves what you type there");
const refused = await fetch(`${it.base}/api/hosts`, {method: "PUT", headers: {"Content-Type": "application/json", Origin: it.base},
                                                     body: JSON.stringify({hosts: ["not a host"]})});
check(refused.status === 400, `a name that isn't a host is refused (${refused.status})`);

if (failures) console.log(it.log);
it.stop();
console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

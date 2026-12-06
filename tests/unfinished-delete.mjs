// A session whose create fails, and whose removal then fails too, doesn't stay
// behind as a stopped session: housekeeping finishes deleting it (multigr8-icl).
// On 2026-12-05 gr8s's API answered 504 to a new session's Pod and then to
// deleting its claim; the claim stayed, listed as stopped.
//
//   node tests/unfinished-delete.mjs
//
// A GUI on the fake API, which fails the requests a test names.
import {startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

const it = await startGuiOnFake({sessions: 2, running: 2});
const sessions = async () => (await (await fetch(`${it.base}/api/sessions`)).json());
check(await until(async () => (await sessions()).length === 2, 30), "the GUI is up");

it.fake.fail("POST", /\/pods$/);
it.fake.fail("DELETE", /\/persistentvolumeclaims\/[^/]+$/);
const made = await fetch(`${it.base}/api/sessions`, {method: "POST", headers: {Origin: it.base, "Content-Type": "application/json"},
  body: JSON.stringify({agent: "bash", title: "Unlucky"})});
check(!made.ok, `the create fails (${made.status})`);
const left = (await sessions()).find((s) => s.title === "Unlucky");
const claim = left && it.fake.get("persistentvolumeclaims", left.name);
check(claim?.metadata.annotations["multigr8.gr8s.io/desired"] === "deleted", "its claim is left, marked deleted");

// Housekeeping runs every 20 s.
check(await until(async () => !it.fake.get("persistentvolumeclaims", left?.name), 45), "housekeeping deletes the claim");
check(await until(async () => !(await sessions()).some((s) => s.title === "Unlucky"), 5), "and it isn't listed");
check(!!it.fake.get("pods", "s-load-0000") && !!it.fake.get("persistentvolumeclaims", "s-load-0001"),
      "the other sessions are untouched");

it.stop();
console.log(failures ? `${failures} failed` : "all passed");
process.exit(failures ? 1 : 0);

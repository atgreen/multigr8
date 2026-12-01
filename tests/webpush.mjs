// Web Push (multigr8-5r0): a subscribed browser gets the GUI's notifications through
// its push service: VAPID-signed (RFC 8292) and encrypted for it (RFC 8291), which
// this test checks with Node's own crypto, playing the push service. A push service
// that says the subscription is gone (410) has it dropped.
//
//   node tests/webpush.mjs
//
// A GUI on the fake API; MULTIGR8_PUSH_INSECURE lets the stand-in push service be http.
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import {freePort, startGuiOnFake, until} from "./harness.mjs";

let failures = 0;
const check = (ok, what) => { console.log(`${ok ? "ok  " : "FAIL"} ${what}`); if (!ok) failures++; };

// The browser's side of a subscription.
const browser = crypto.createECDH("prime256v1");
const uaPublic = browser.generateKeys();
const auth = crypto.randomBytes(16);

const received = [];
let answer = 201;
const pushPort = await freePort();
http.createServer((request, response) => {
  const chunks = [];
  request.on("data", (c) => chunks.push(c));
  request.on("end", () => {
    received.push({headers: request.headers, url: request.url, body: Buffer.concat(chunks)});
    response.writeHead(answer); response.end();
  });
}).listen(pushPort, "127.0.0.1");

const it = await startGuiOnFake({sessions: 2, running: 2, env: {MULTIGR8_PUSH_INSECURE: "1"}});
const call = (method, p, body) => fetch(it.base + p, {method, headers: {Origin: it.base, "Content-Type": "application/json"},
                                                     body: body && JSON.stringify(body)});
const {publicKey} = await (await call("GET", "/api/push/key")).json();
check(Buffer.from(publicKey, "base64url").length === 65, "the GUI offers its VAPID key");
check((await call("GET", "/api/push/key").then((r) => r.json())).publicKey === publicKey, "the same each time");
const bad = await call("POST", "/api/push/subscriptions", {endpoint: `http://127.0.0.1:${pushPort}/push/1`, keys: {p256dh: "AAAA", auth: "AAAA"}});
check(bad.status === 400, "a subscription with bad keys is refused");
const endpoint = `http://127.0.0.1:${pushPort}/push/1`;
const ok = await call("POST", "/api/push/subscriptions",
  {endpoint, keys: {p256dh: uaPublic.toString("base64url"), auth: auth.toString("base64url")}});
check(ok.status === 201, "a browser subscribes");

// A session that finishes notifies.
const secret = fs.readFileSync(path.join(it.work, "data", "secret"), "utf8").trim();
const finish = (name) => fetch(`${it.hooks}/hook/${name}?state=finished`, {method: "POST", body: "",
  headers: {Authorization: `Bearer ${crypto.createHmac("sha256", secret).update(`hook:${name}`).digest("base64url")}`}});
await finish("s-load-0000");
check(await until(() => received.length === 1, 10, 100), "a finishing session is pushed to it");
const push = received[0];
check(push.headers["content-encoding"] === "aes128gcm" && Number(push.headers.ttl) > 0, "encrypted as aes128gcm, with a TTL");

// VAPID: a JWT for the push service's origin, signed with the key it names.
const [, token, key] = push.headers.authorization.match(/^vapid t=([^,]+), k=(.+)$/) || [];
const [h, c, s] = token.split(".");
const claims = JSON.parse(Buffer.from(c, "base64url"));
const point = Buffer.from(key, "base64url");
const jwk = {kty: "EC", crv: "P-256", x: point.subarray(1, 33).toString("base64url"), y: point.subarray(33).toString("base64url")};
const verified = crypto.verify("sha256", Buffer.from(`${h}.${c}`), {key: crypto.createPublicKey({key: jwk, format: "jwk"}), dsaEncoding: "ieee-p1363"},
                               Buffer.from(s, "base64url"));
check(verified && key === publicKey, "the VAPID JWT verifies with the GUI's key");
check(claims.aud === `http://127.0.0.1:${pushPort}` && claims.exp > Date.now() / 1000 && claims.exp < Date.now() / 1000 + 86400,
      `for the push service's origin, expiring within a day (${claims.aud})`);

// RFC 8291, decrypted as a browser would.
const body = push.body;
const salt = body.subarray(0, 16), idlen = body[20], asPublic = body.subarray(21, 21 + idlen), sealed = body.subarray(21 + idlen);
const shared = browser.computeSecret(asPublic);
const ikm = Buffer.from(crypto.hkdfSync("sha256", shared, auth, Buffer.concat([Buffer.from("WebPush: info\0"), uaPublic, asPublic]), 32));
const cek = Buffer.from(crypto.hkdfSync("sha256", ikm, salt, Buffer.from("Content-Encoding: aes128gcm\0"), 16));
const nonce = Buffer.from(crypto.hkdfSync("sha256", ikm, salt, Buffer.from("Content-Encoding: nonce\0"), 12));
let note = null;
try {
  const decipher = crypto.createDecipheriv("aes-128-gcm", cek, nonce);
  decipher.setAuthTag(sealed.subarray(sealed.length - 16));
  const plain = Buffer.concat([decipher.update(sealed.subarray(0, sealed.length - 16)), decipher.final()]);
  note = JSON.parse(plain.subarray(0, plain.lastIndexOf(2)).toString());
} catch (error) { console.log("     ", error.message); }
check(note?.title === "Load 0 finished" && note.url === "/#s-load-0000", `the browser decrypts it: ${JSON.stringify(note)}`);

// Gone: dropped.
answer = 410;
await finish("s-load-0001");
check(await until(() => received.length === 2, 10, 100), "the next is pushed too");
const store = `${it.fake.url}/api/v1/namespaces/${it.fake.namespace}/configmaps/multigr8-push`;
check(await until(async () => JSON.parse((await (await fetch(store)).json()).data.subscriptions).length === 0, 10),
      "and a push service's 410 drops the subscription");
check((await fetch(it.base + "/sw.js")).headers.get("content-type").startsWith("text/javascript"), "the service worker is served at /sw.js");

console.log(failures ? `\n${failures} failed` : "\nall passed");
process.exit(failures ? 1 : 0);

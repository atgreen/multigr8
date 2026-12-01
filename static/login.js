"use strict";
if (new URLSearchParams(location.search).has("failed")) {
  document.getElementById("login-error").textContent = "That password is not right.";
}

// Passkeys (multigr8-uss): offered when the browser has WebAuthn.
const b64 = {
  decode: (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0)),
  encode: (buffer) => btoa(String.fromCharCode(...new Uint8Array(buffer))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""),
};
const passkey = document.getElementById("passkey-login");
if (window.PublicKeyCredential) {
  passkey.hidden = false;
  passkey.addEventListener("click", async () => {
    const error = document.getElementById("login-error");
    error.textContent = "";
    try {
      const options = await (await fetch("/login/passkey/options", {method: "POST"})).json();
      const credential = await navigator.credentials.get({publicKey: {
        ...options, challenge: b64.decode(options.challenge),
        allowCredentials: options.allowCredentials.map((c) => ({...c, id: b64.decode(c.id)})),
      }});
      const response = await fetch("/login/passkey", {method: "POST", headers: {"Content-Type": "application/json"},
        body: JSON.stringify({id: b64.encode(credential.rawId),
                              clientDataJSON: b64.encode(credential.response.clientDataJSON),
                              authenticatorData: b64.encode(credential.response.authenticatorData),
                              signature: b64.encode(credential.response.signature)})});
      if (response.ok) location.href = "/";
      else error.textContent = "That passkey didn't sign you in.";
    } catch (e) {
      error.textContent = `No passkey: ${e.message}`;
    }
  });
}

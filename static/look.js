// The look this browser chose (multigr8-vqn), set before the page paints so it
// never flashes the other one. app.js switches it; this only reads it.
try {
  if (JSON.parse(localStorage.getItem("multigr8.look") || "null") === "acme") {
    document.documentElement.dataset.look = "acme";
    document.querySelector('meta[name="theme-color"]')?.setAttribute("content", "#8888cc");
  }
} catch (_) { /* private mode: the default look */ }

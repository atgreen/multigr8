// The service worker (multigr8-5r0): it shows what the GUI pushes, with the page
// closed, and a tap opens the session it is about.
"use strict";
self.addEventListener("push", (event) => {
  let note = {title: "multigr8", body: ""};
  try { note = event.data.json(); } catch (_) { /* a push with no payload */ }
  event.waitUntil(self.registration.showNotification(note.title, {
    body: note.body, tag: note.tag || undefined, icon: "/static/icon.svg", data: {url: note.url || "/"},
  }));
});
self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const url = new URL(event.notification.data?.url || "/", self.location.origin).href;
  event.waitUntil(self.clients.matchAll({type: "window"}).then((windows) => {
    const open = windows.find((w) => new URL(w.url).origin === self.location.origin);
    return open ? open.navigate(url).then((w) => w?.focus()) : self.clients.openWindow(url);
  }));
});

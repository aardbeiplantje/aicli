// the theme and the look of the chat (the same settings in this browser)
(function () {
  try {
    var t = localStorage.getItem("aicli-theme"), l = localStorage.getItem("aicli-look");
    if (t) { document.documentElement.setAttribute("data-theme", t); }
    if (l) { document.documentElement.setAttribute("data-look", l); }
  } catch (e) { /* no storage: the system's */ }
})();
// the sign-in buttons: only for the providers set up on the server (GET /auth/providers, which says
// which ones; a button for a provider that is not set up is not shown, nor the divider above them)
fetch("/auth/providers", { credentials: "same-origin" }).then(function (r) {
  return r.ok ? r.json() : {};
}).then(function (p) {
  var any = false;
  ["google", "github"].forEach(function (name) {
    if (p && p[name] === true) { document.getElementById(name).hidden = false; any = true; }
  });
  document.getElementById("or").hidden = !any;
}).catch(function () { /* no list: no buttons */ });
// the sign-in with Google or GitHub replaces this page in the history: a plain link would keep the login page
// before the chat, and back would show it, then forward it again. A new tab (a modifier key, the middle button)
// keeps the link's own behaviour.
["google", "github"].forEach(function (name) {
  document.getElementById(name).addEventListener("click", function (ev) {
    if (ev.button !== 0 || ev.ctrlKey || ev.metaKey || ev.shiftKey || ev.altKey) { return; }
    ev.preventDefault();
    location.replace(ev.currentTarget.href);
  });
});
// a login from another device: the QR code of a logged-in browser (#qr=TICKET, not sent anywhere
// but here). The ticket is asked about (peek: nothing used) and used only when the user confirms.
var qrTicket = null;
var qrMatch = location.hash.match(/^#qr=([A-Za-z0-9_-]{20,})$/);
// the text of a wait (a 429): Retry-After is in seconds, from auth.pl; nginx's own 429 has none
function waitText(r) {
  var wait = parseInt(r.headers.get("Retry-After"), 10);
  if (isNaN(wait)) { return "too many tries: wait a while, then try again"; }
  return "too many tries: wait " + (wait >= 120 ? Math.ceil(wait / 60) + " minutes" : wait + " seconds") + ", then try again";
}
// a browser that is logged in has no use for this page: it goes to the chat (GET /auth/me answers 200 with
// a login, 401 without one). location.replace, so the login page is not kept in the history for the back
// button. A ticket from another device (#qr=) is not checked: that page asks for its own code.
function leaveIfLoggedIn() {
  if (location.hash.indexOf("#qr=") === 0) { return; }
  fetch("/auth/me", { credentials: "same-origin", cache: "no-store" }).then(function (r) {
    if (r.ok) { location.replace("/"); }
  }).catch(function () { /* no answer: the page stays, and the login works as before */ });
}
leaveIfLoggedIn();
// the back button can bring the page back from the browser's cache, which does not run the script again
window.addEventListener("pageshow", function (ev) { if (ev.persisted) { leaveIfLoggedIn(); } });
if (qrMatch) {
  qrTicket = qrMatch[1];
  history.replaceState(null, "", "/login.html");
  document.getElementById("f").hidden = true;
  var qrErr = document.getElementById("qrerr");
  fetch("/auth/qr/peek", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ ticket: qrTicket }) }).then(function (r) {
      if (!r.ok) { throw new Error("no"); }
      return r.json();
    }).then(function (d) {
      document.getElementById("qruser").textContent = d.user;
      document.getElementById("qrask").hidden = false;
      document.getElementById("qrcode").focus();
    }).catch(function () {
      qrErr.textContent = "this code is not valid any more (it lasts two minutes, once): make a new one";
    });
}
// the login: the ticket and the code of the account's app. A wrong code uses the ticket up.
document.getElementById("qryes").addEventListener("click", function () {
  var qrErr = document.getElementById("qrerr");
  var code = document.getElementById("qrcode").value;
  if (!/^[0-9]{6}$/.test(code)) { qrErr.textContent = "type the six digits the app shows"; return; }
  fetch("/auth/qr/redeem", { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ ticket: qrTicket, code: code }) }).then(function (r) {
      if (r.ok) { location.replace("/"); return; }
      if (r.status === 429) { qrErr.textContent = waitText(r); return; }
      if (r.status === 403) { qrErr.textContent = "another device needs the two-step login, which is not on for this account"; return; }
      if (r.status === 401) { qrErr.textContent = "the code is wrong, or this QR code is used up: make a new one on the other device"; return; }
      qrErr.textContent = "the login does not answer";
    }).catch(function () { qrErr.textContent = "the login does not answer"; });
});
document.getElementById("qrno").addEventListener("click", function () {
  qrTicket = null;
  document.getElementById("qrask").hidden = true;
  document.getElementById("f").hidden = false;
});
// the eye: the password shows as text for three seconds, then it is hidden again (or at once
// when the form is sent, or the page is left)
(function () {
  var pw = document.getElementById("pw"), peek = document.getElementById("peek"), timer = null;
  function hide() {
    clearTimeout(timer); timer = null;
    pw.type = "password"; peek.setAttribute("aria-pressed", "false");
  }
  peek.addEventListener("click", function () {
    if (timer) { hide(); return; }
    pw.type = "text"; peek.setAttribute("aria-pressed", "true");
    timer = setTimeout(hide, 3000);
  });
  document.getElementById("f").addEventListener("submit", hide);
  window.addEventListener("pagehide", hide);
})();
document.getElementById("f").addEventListener("submit", function (ev) {
  ev.preventDefault();
  var d = new URLSearchParams(new FormData(ev.target));
  var errEl = document.getElementById("err");
  fetch("/auth/login", { method: "POST", body: d, credentials: "same-origin" }).then(function (r) {
    if (r.ok) { location.replace("/"); return; } // not location.href: the login page stays out of the history
    if (r.status === 429) { errEl.textContent = waitText(r); return; } // the account or the address waits
    if (r.status === 401) {
      // the code is typed again: the password stays
      errEl.textContent = "wrong user, password or code";
      document.getElementById("code").value = "";
      return;
    }
    errEl.textContent = "the login does not answer";
  }).catch(function () { errEl.textContent = "the login does not answer"; });
});

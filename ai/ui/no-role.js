// the page of an account without a role for the chat (nginx shows it for the gate's 403): the theme and the
// look of the chat, and the logout (the login page sends a browser that is logged in back here)
(function () {
  try {
    var t = localStorage.getItem("aicli-theme"), l = localStorage.getItem("aicli-look");
    if (t) { document.documentElement.setAttribute("data-theme", t); }
    if (l) { document.documentElement.setAttribute("data-look", l); }
  } catch (e) { /* no storage: the system's */ }
  document.getElementById("logout").addEventListener("click", function () {
    fetch("/auth/logout", { method: "POST", credentials: "same-origin" })
      .catch(function () { /* the page goes to the login anyway */ })
      .then(function () { location.replace("/login.html"); });
  });
})();

// Standby portal — live data plane.
//
// Every value on the app pages comes from the session-authenticated
// /portal/api/ endpoints at load time. There is no sample data: when
// a value does not exist yet (no live provider, no completed jobs),
// the API returns null and the page renders a dash. A 401 from any
// call means the session is gone — the browser goes to the login
// page. All user-derived strings are inserted with textContent, so
// queue names, display names, and emails can never inject markup.

(function () {
  "use strict";

  var toast = document.querySelector(".toast");
  var toastTimer = null;

  function showToast(msg) {
    if (!toast) return;
    toast.textContent = msg;
    toast.hidden = false;
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { toast.hidden = true; }, 3600);
  }

  function fail(msg) {
    showToast(msg || "Something went wrong — try reloading the page.");
  }

  // fetch wrapper: 401 -> login page; other non-2xx -> rejected
  // promise carrying the server's error message.
  function api(path, opts) {
    return fetch(path, opts || {}).then(function (res) {
      if (res.status === 401) {
        window.location.href = "login.html";
        throw new Error("unauthenticated");
      }
      if (!res.ok) {
        return res.json().catch(function () { return {}; }).then(function (body) {
          var m = body && body.error && body.error.message;
          throw new Error(m || ("request failed (" + res.status + ")"));
        });
      }
      return res;
    });
  }

  function apiJson(path, opts) {
    return api(path, opts).then(function (res) { return res.json(); });
  }

  function postJson(path, obj) {
    return apiJson(path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(obj || {}),
    });
  }

  // ---------- formatting ----------

  function fmtTokens(n) {
    if (n === null || n === undefined) return "—";
    if (n >= 1000000) return (n / 1000000).toFixed(1).replace(/\.0$/, "") + "M";
    if (n >= 1000) return (n / 1000).toFixed(1).replace(/\.0$/, "") + "K";
    return String(n);
  }

  function fmtDate(secs) {
    if (!secs) return "—";
    return new Date(secs * 1000).toLocaleDateString("en-US", {
      month: "short", day: "numeric", year: "numeric",
    });
  }

  function fmtDateTime(secs) {
    if (!secs) return "—";
    return new Date(secs * 1000).toLocaleString("en-US", {
      month: "short", day: "numeric", hour: "numeric", minute: "2-digit",
    });
  }

  function cap(s) {
    return s ? s.charAt(0).toUpperCase() + s.slice(1) : s;
  }

  // ---------- tiny DOM builder (textContent only) ----------

  function h(tag, cls, text) {
    var el = document.createElement(tag);
    if (cls) el.className = cls;
    if (text !== undefined && text !== null) el.textContent = text;
    return el;
  }

  function clear(node) {
    while (node.firstChild) node.removeChild(node.firstChild);
  }

  function logout() {
    fetch("/auth/logout", { method: "POST" }).then(function () {
      window.location.href = "login.html";
    }, function () {
      window.location.href = "login.html";
    });
  }

  function wireLogout() {
    var link = document.querySelector("[data-logout]");
    if (link) {
      link.addEventListener("click", function (event) {
        event.preventDefault();
        logout();
      });
    }
  }

  // ---------- dashboard ----------

  function stat(label, valueNode) {
    var wrap = h("div", "qstat");
    wrap.appendChild(h("p", "k", label));
    wrap.appendChild(valueNode);
    return wrap;
  }

  function statText(label, text) {
    return stat(label, h("p", "v", text));
  }

  function renderTicket(status, queues) {
    var name = document.getElementById("ticket-name");
    if (queues.length === 1) {
      name.textContent = "QUEUE " + queues[0].name;
    } else if (queues.length > 1) {
      name.textContent = queues.length + " QUEUES";
    } else {
      name.textContent = "NO QUEUES YET";
    }
    document.getElementById("ticket-burst").textContent =
      status.burst_tok_per_sec === null ? "—" : "~" + status.burst_tok_per_sec;
    document.getElementById("ticket-floor").textContent =
      status.floor_tok_per_sec === null ? "—" : String(status.floor_tok_per_sec);
    document.getElementById("ticket-wait").textContent =
      status.median_wait_secs === null ? "—" : "~" + status.median_wait_secs;
  }

  function renderQueues(queues) {
    var list = document.getElementById("queue-list");
    clear(list);
    if (queues.length === 0) {
      var empty = h("div", "queue-card");
      empty.appendChild(h("h3", "queue-name", "No queues yet"));
      empty.appendChild(h("p", "block-note",
        "Create your first queue to get an API key. Portal logins are free — you only pay per queue."));
      list.appendChild(empty);
      return;
    }
    queues.forEach(function (q) {
      var card = h("article", "queue-card");
      var top = h("div", "queue-top");
      top.appendChild(h("h3", "queue-name", q.name));
      var pill = h("span", q.status === "serving" ? "pill pill-live" : "pill", cap(q.status));
      top.appendChild(pill);
      card.appendChild(top);

      var stats = h("div", "queue-stats");
      var model = stat("MODEL", h("p", "v mono", q.model));
      stats.appendChild(model);
      stats.appendChild(statText("PRIORITY SCORE", String(q.priority_score)));
      stats.appendChild(statText("TOKENS SERVED THIS MONTH", fmtTokens(q.tokens_served_this_month)));

      var speedV = h("p", "v");
      if (q.speed_now.tok_per_sec === null) {
        speedV.appendChild(document.createTextNode("—"));
        var ofNull = h("span", "of", " tok/s · " + q.speed_now.mode);
        speedV.appendChild(ofNull);
      } else {
        var prefix = q.speed_now.mode === "burst" ? "~" : "";
        speedV.appendChild(document.createTextNode(prefix + q.speed_now.tok_per_sec));
        var label = q.speed_now.mode === "burst"
          ? " tok/s · burst"
          : (q.status === "maintenance" ? " tok/s · maintenance rate" : " tok/s · at floor");
        speedV.appendChild(h("span", "of", label));
      }
      stats.appendChild(stat("SPEED NOW", speedV));

      var streams = h("p", "v", String(q.concurrent_streams.cap));
      if (q.concurrent_streams.in_flight > 0) {
        streams.appendChild(h("span", "of", " · " + q.concurrent_streams.in_flight + " in flight"));
      }
      stats.appendChild(stat("CONCURRENT STREAMS", streams));

      if (q.plan) {
        stats.appendChild(statText("PLAN",
          cap(q.plan.tier) + " · $" + (q.plan.price_cents / 100).toFixed(0) + "/mo"));
        var subText = "Not started";
        if (q.plan.subscription) {
          subText = cap(q.plan.subscription.status);
          if (q.plan.subscription.next_renewal) {
            subText += " · renews " +
              new Date(q.plan.subscription.next_renewal * 1000).toLocaleDateString();
          }
        }
        stats.appendChild(statText("SUBSCRIPTION", subText));
      }
      card.appendChild(stats);
      list.appendChild(card);
    });
  }

  function renderKeys(queues) {
    var box = document.getElementById("key-rows");
    clear(box);
    var any = false;
    queues.forEach(function (q) {
      q.keys.forEach(function (k) {
        any = true;
        var row = h("div", "row");
        var main = h("div", "row-main");
        main.appendChild(h("p", "row-title", q.name + " key"));
        main.appendChild(h("p", "row-sub key-mask",
          "sk-standby-••••••••" + (k.suffix || "")));
        row.appendChild(main);
        var meta = h("div", "row-meta");
        var dates = h("p", "row-dates");
        dates.appendChild(h("span", "k", "CREATED"));
        dates.appendChild(document.createElement("br"));
        dates.appendChild(document.createTextNode(fmtDate(k.created_at)));
        meta.appendChild(dates);
        if (k.revoked) {
          meta.appendChild(h("span", "pill", "Revoked"));
        } else if (q.role === "owner" || q.role === "admin") {
          var btn = h("button", "btn btn-small", "Revoke");
          btn.type = "button";
          btn.addEventListener("click", function () {
            if (!window.confirm("Revoke the API key for " + q.name + "? Clients using it will get 401s.")) return;
            postJson("/portal/api/queues/" + encodeURIComponent(q.id) +
                     "/keys/" + encodeURIComponent(k.id) + "/revoke")
              .then(function () { showToast("Key revoked for " + q.name + "."); loadDashboard(); })
              .catch(function (err) { fail(err.message); });
          });
          meta.appendChild(btn);
        }
        row.appendChild(meta);
        box.appendChild(row);
      });
    });
    if (!any) {
      box.appendChild(h("p", "empty-note", "No keys yet — keys are created with their queue."));
    }
  }

  function renderMembers(queues) {
    var box = document.getElementById("member-rows");
    clear(box);
    var any = false;
    var multi = queues.length > 1;
    queues.forEach(function (q) {
      q.members.forEach(function (m) {
        any = true;
        var row = h("div", "row");
        var main = h("div", "row-main");
        main.appendChild(h("p", "row-title", m.user || m.email || ("User " + m.user_id)));
        main.appendChild(h("p", "row-sub",
          (m.email || "") + (multi ? " · " + q.name : "")));
        row.appendChild(main);
        var meta = h("div", "row-meta");
        meta.appendChild(h("span", m.role === "owner" ? "role role-owner" : "role", cap(m.role)));
        row.appendChild(meta);
        box.appendChild(row);
      });
    });
    if (!any) {
      box.appendChild(h("p", "empty-note", "No members yet."));
    }
  }

  function loadDashboard() {
    return Promise.all([
      apiJson("/portal/api/queues"),
      apiJson("/portal/api/status"),
    ]).then(function (results) {
      var queues = results[0].queues;
      var status = results[1];
      document.getElementById("plan-strip").textContent =
        queues.length + (queues.length === 1 ? " queue" : " queues") +
        " · Flat rate per queue — portal logins are free and unlimited.";
      renderTicket(status, queues);
      renderQueues(queues);
      renderKeys(queues);
      renderMembers(queues);
    }).catch(function (err) {
      if (err.message !== "unauthenticated") fail(err.message);
    });
  }

  function wireNewQueue() {
    var toggle = document.getElementById("new-queue-toggle");
    var form = document.getElementById("new-queue-form");
    var input = document.getElementById("new-queue-name");
    var reveal = document.getElementById("new-key-reveal");
    var revealKey = document.getElementById("new-key-value");
    if (!toggle) return;
    toggle.addEventListener("click", function () {
      form.hidden = !form.hidden;
      if (!form.hidden) input.focus();
    });
    document.getElementById("new-queue-cancel").addEventListener("click", function () {
      form.hidden = true;
    });
    document.getElementById("new-queue-create").addEventListener("click", function () {
      var name = input.value.trim();
      if (!name) { fail("Give the queue a name first."); return; }
      postJson("/portal/api/queues", { name: name }).then(function (res) {
        input.value = "";
        form.hidden = true;
        revealKey.textContent = res.api_key;
        reveal.hidden = false;
        showToast("Queue " + res.queue.name + " created.");
        loadDashboard();
      }).catch(function (err) { fail(err.message); });
    });
    document.getElementById("new-key-done").addEventListener("click", function () {
      reveal.hidden = true;
      revealKey.textContent = "";
    });
  }

  // ---------- settings ----------

  function loadSettings() {
    return apiJson("/portal/api/me").then(function (me) {
      document.getElementById("profile-name").textContent =
        me.user.display_name || me.user.email || "—";
      document.getElementById("profile-email").textContent = me.user.email || "—";
      document.getElementById("profile-since").textContent = fmtDate(me.user.created_at);

      var ibox = document.getElementById("identity-rows");
      clear(ibox);
      me.identities.forEach(function (idn) {
        var row = h("div", "row");
        var main = h("div", "row-main");
        main.appendChild(h("p", "row-title", cap(idn.provider)));
        main.appendChild(h("p", "row-sub",
          idn.linked ? (idn.email || "Connected") : "Not connected"));
        row.appendChild(main);
        var meta = h("div", "row-meta");
        if (idn.linked) meta.appendChild(h("span", "pill pill-live", "Connected"));
        row.appendChild(meta);
        ibox.appendChild(row);
      });

      var sbox = document.getElementById("session-rows");
      clear(sbox);
      me.sessions.forEach(function (sess) {
        var row = h("div", "row");
        var main = h("div", "row-main");
        main.appendChild(h("p", "row-title", sess.current ? "Current session" : "Session"));
        main.appendChild(h("p", "row-sub",
          "Started " + fmtDateTime(sess.created_at) +
          " · Last active " + fmtDateTime(sess.last_seen_at)));
        row.appendChild(main);
        var meta = h("div", "row-meta");
        if (sess.current) {
          meta.appendChild(h("span", "pill pill-live", "This device"));
        } else {
          var btn = h("button", "btn btn-small", "Revoke");
          btn.type = "button";
          btn.addEventListener("click", function () {
            postJson("/portal/api/sessions/" + sess.id + "/revoke")
              .then(function () { showToast("Session revoked."); loadSettings(); })
              .catch(function (err) { fail(err.message); });
          });
          meta.appendChild(btn);
        }
        row.appendChild(meta);
        sbox.appendChild(row);
      });
    }).catch(function (err) {
      if (err.message !== "unauthenticated") fail(err.message);
    });
  }

  // ---------- login ----------

  function checkLogin() {
    // Already signed in? Skip the login page.
    fetch("/portal/api/me").then(function (res) {
      if (res.ok) window.location.href = "dashboard.html";
    }).catch(function () { /* stay on the login page */ });
  }

  // ---------- boot ----------

  wireLogout();
  var page = document.body.getAttribute("data-page");
  if (page === "dashboard") {
    wireNewQueue();
    loadDashboard();
  } else if (page === "settings") {
    loadSettings();
  } else if (page === "login") {
    checkLogin();
  }
})();

// Standby portal skeleton — the only script: honest placeholders.
// Anything marked data-placeholder is not wired to a backend yet;
// intercept the click and say so instead of letting it dead-end.
(function () {
  var toast = document.querySelector(".toast");
  var timer = null;

  function showToast() {
    if (!toast) return;
    toast.hidden = false;
    if (timer) clearTimeout(timer);
    timer = setTimeout(function () { toast.hidden = true; }, 3200);
  }

  document.addEventListener("click", function (event) {
    var el = event.target.closest("[data-placeholder]");
    if (!el) return;
    event.preventDefault();
    showToast();
  });
})();

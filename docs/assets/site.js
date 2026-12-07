/* Earmark website: theme toggle, gentle reveal, copy button. No network, no storage except the theme choice. */
(function () {
  "use strict";
  var doc = document.documentElement;
  var dark = window.matchMedia("(prefers-color-scheme: dark)");
  var toggle = document.getElementById("theme-toggle");

  function effective() { return doc.getAttribute("data-theme") || (dark.matches ? "dark" : "light"); }
  function label() {
    if (toggle) toggle.setAttribute("aria-label", effective() === "dark" ? "Switch to light mode" : "Switch to dark mode");
  }
  var forced = /[?&]theme=(light|dark)/.exec(location.search);
  if (forced) doc.setAttribute("data-theme", forced[1]);
  label();
  if (toggle) {
    toggle.addEventListener("click", function () {
      var next = effective() === "dark" ? "light" : "dark";
      doc.setAttribute("data-theme", next);
      try { localStorage.setItem("earmark-theme", next); } catch (e) {}
      label();
    });
  }
  dark.addEventListener("change", label);

  // Content is visible by default. Hiding starts only after the observer is confirmed to work, and a timer shows everything regardless.
  var items = Array.prototype.slice.call(document.querySelectorAll(".reveal"));
  var calm = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  function showAll() { doc.classList.remove("reveal-on"); items.forEach(function (el) { el.classList.add("in"); }); }
  if (!calm && "IntersectionObserver" in window) {
    var vh = window.innerHeight || 800;
    var io = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); } });
    }, { rootMargin: "0px 0px -6% 0px", threshold: 0.01 });
    items.forEach(function (el) {
      if (el.getBoundingClientRect().top < vh) el.classList.add("in"); else io.observe(el);
    });
    doc.classList.add("reveal-on");
    setTimeout(showAll, 1500);
  }

  Array.prototype.forEach.call(document.querySelectorAll("[data-copy]"), function (btn) {
    btn.addEventListener("click", function () {
      var target = document.querySelector(btn.getAttribute("data-copy"));
      if (!target) return;
      var text = target.textContent;
      var done = function () { btn.textContent = "Copied"; setTimeout(function () { btn.textContent = "Copy"; }, 1800); };
      if (navigator.clipboard && navigator.clipboard.writeText) navigator.clipboard.writeText(text).then(done, function () {});
      else {
        var r = document.createRange(); r.selectNodeContents(target);
        var s = window.getSelection(); s.removeAllRanges(); s.addRange(r);
        try { document.execCommand("copy"); done(); } catch (e) {}
      }
    });
  });
})();

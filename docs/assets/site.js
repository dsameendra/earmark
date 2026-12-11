/* Earmark website. Theme toggle, active section, staged reveal, hero parallax, feature tabs, counters, copy buttons.
   No network, no storage except the theme choice. Everything is optional: without this script the page is fully readable. */
(function () {
  "use strict";
  var doc = document.documentElement;
  var $ = function (s, r) { return (r || document).querySelector(s); };
  var $$ = function (s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); };
  var dark = window.matchMedia("(prefers-color-scheme: dark)");
  var calm = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var toggle = $("#theme-toggle");

  /* Theme. Screenshots follow it through <source data-dark>, whose media query is widened or narrowed here. */
  function effective() { return doc.getAttribute("data-theme") || (dark.matches ? "dark" : "light"); }
  function syncTheme() {
    var d = effective() === "dark";
    if (toggle) toggle.setAttribute("aria-label", d ? "Switch to light mode" : "Switch to dark mode");
    $$("source[data-dark]").forEach(function (s) { s.media = d ? "all" : "not all"; });
  }
  var forced = /[?&]theme=(light|dark)/.exec(location.search);
  if (forced) doc.setAttribute("data-theme", forced[1]);
  syncTheme();
  if (toggle) toggle.addEventListener("click", function () {
    var next = effective() === "dark" ? "light" : "dark";
    var apply = function () {
      doc.setAttribute("data-theme", next);
      try { localStorage.setItem("earmark-theme", next); } catch (e) {}
      syncTheme();
    };
    if (!calm && document.startViewTransition) document.startViewTransition(apply);
    else if (!calm) { doc.classList.add("theme-fade"); apply(); setTimeout(function () { doc.classList.remove("theme-fade"); }, 420); }
    else apply();
  });
  dark.addEventListener("change", syncTheme);

  /* Menu (mobile) closes after a choice. */
  var menu = $(".menu");
  if (menu) $$("a", menu).forEach(function (a) { a.addEventListener("click", function () { menu.removeAttribute("open"); }); });

  /* Reveal: visible by default; hidden only after the observer is confirmed to work, and a timer shows everything regardless. */
  var items = $$(".reveal");
  var counters = $$("[data-count]");
  function countUp(el) {
    var end = parseInt(el.getAttribute("data-count"), 10), t0 = null;
    if (calm || !end) { el.textContent = end; return; }
    function step(t) {
      if (t0 === null) t0 = t;
      var p = Math.min(1, (t - t0) / 1100), e = 1 - Math.pow(1 - p, 3);
      el.textContent = Math.round(end * e);
      if (p < 1) requestAnimationFrame(step);
    }
    el.textContent = "0";
    requestAnimationFrame(step);
    setTimeout(function () { el.textContent = end; }, 1500);
  }
  function showAll() { doc.classList.remove("reveal-on"); items.forEach(function (el) { el.classList.add("in"); }); counters.forEach(function (c) { c.textContent = c.getAttribute("data-count"); }); }
  var confirmed = false;
  if (!calm && "IntersectionObserver" in window) {
    try {
      var vh = window.innerHeight || 800;
      var io = new IntersectionObserver(function (entries) {
        if (!confirmed) { confirmed = true; doc.classList.add("reveal-on"); }
        entries.forEach(function (e) {
          if (!e.isIntersecting) return;
          e.target.classList.add("in"); io.unobserve(e.target);
          if (e.target.hasAttribute("data-count")) countUp(e.target);
        });
      }, { rootMargin: "0px 0px -6% 0px", threshold: 0.01 });
      items.forEach(function (el) { if (el.getBoundingClientRect().top < vh) el.classList.add("in"); else io.observe(el); });
      counters.forEach(function (c) { io.observe(c); });
      /* Hiding starts only once the observer has called back (it does so right after observe()); if it never does, everything is shown. */
      setTimeout(function () { if (!confirmed) showAll(); }, 1500);
    } catch (e) { showAll(); }
  }

  /* Active section in the nav, and a scroll progress line. */
  var links = $$(".nav nav a[href^='#'], .nav nav a[href*='index.html#']");
  var map = {};
  links.forEach(function (a) { var id = a.getAttribute("href").split("#")[1]; if (id) (map[id] = map[id] || []).push(a); });
  function mark(id) { links.forEach(function (a) { var on = id && a.getAttribute("href").split("#")[1] === id; if (on) a.setAttribute("aria-current", "true"); else a.removeAttribute("aria-current"); }); }
  if ("IntersectionObserver" in window && Object.keys(map).length) {
    var secs = Object.keys(map).map(function (id) { return document.getElementById(id); }).filter(Boolean);
    var so = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) { if (e.isIntersecting) mark(e.target.id); });
    }, { rootMargin: "-45% 0px -50% 0px" });
    secs.forEach(function (s) { so.observe(s); });
  }

  /* Hero: the window rises and levels as you scroll; a few degrees of tilt follow a fine pointer. */
  var stage = $(".stage"), frame = stage && $(".frame", stage);
  var chips = $$(".chip");
  var tx = 0, ty = 0, cx = 0, cy = 0, ticking = false;
  function paint() {
    ticking = false;
    var y = window.scrollY || 0;
    var h = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
    doc.style.setProperty("--progress", (y / h).toFixed(4));
    if (!frame || calm || window.innerWidth < 760) return;
    var p = Math.min(1, y / (stage.offsetHeight * 0.75));
    cx += (tx - cx) * 0.12; cy += (ty - cy) * 0.12;
    frame.style.setProperty("--rx", (3 * (1 - p) + cy * -3).toFixed(2));
    frame.style.setProperty("--ry", (cx * 4).toFixed(2));
    frame.style.setProperty("--sc", (0.98 + 0.02 * p).toFixed(4));
    frame.style.setProperty("--ty", (-y * 0.04).toFixed(1));
    chips.forEach(function (c, i) { c.style.setProperty("--cy", (y * (i ? -0.07 : -0.03)).toFixed(1)); });
    if (Math.abs(tx - cx) > 0.002 || Math.abs(ty - cy) > 0.002) request();
  }
  function request() { if (!ticking) { ticking = true; requestAnimationFrame(paint); } }
  window.addEventListener("scroll", request, { passive: true });
  window.addEventListener("resize", request);
  if (stage && !calm && window.matchMedia("(hover: hover) and (pointer: fine)").matches) {
    stage.addEventListener("pointermove", function (e) {
      var r = stage.getBoundingClientRect();
      tx = (e.clientX - r.left) / r.width - 0.5; ty = (e.clientY - r.top) / r.height - 0.5; request();
    });
    stage.addEventListener("pointerleave", function () { tx = 0; ty = 0; request(); });
  }
  request();

  /* Card spotlight follows the pointer. */
  $$(".card").forEach(function (c) {
    c.addEventListener("pointermove", function (e) {
      var r = c.getBoundingClientRect();
      c.style.setProperty("--mx", (e.clientX - r.left) + "px"); c.style.setProperty("--my", (e.clientY - r.top) + "px");
    });
  });

  /* Feature tabs: panels are all visible without script; here they become a tablist with arrow-key support. */
  var tabs = $("[data-tabs]");
  if (tabs) {
    var panels = $$(".panel", tabs);
    var list = document.createElement("div");
    list.className = "seg"; list.setAttribute("role", "tablist"); list.setAttribute("aria-label", "Features");
    var bg = document.createElement("span"); bg.className = "pillbg"; bg.setAttribute("aria-hidden", "true"); list.appendChild(bg);
    var btns = panels.map(function (p, i) {
      var b = document.createElement("button");
      b.type = "button"; b.setAttribute("role", "tab"); b.id = "tab-" + p.id; b.setAttribute("aria-controls", p.id);
      b.innerHTML = '<svg class="i" aria-hidden="true"><use href="#' + p.getAttribute("data-icon") + '"/></svg>';
      b.appendChild(document.createTextNode(p.getAttribute("data-label")));
      b.addEventListener("click", function () { select(i, false); });
      list.appendChild(b);
      p.setAttribute("role", "tabpanel"); p.setAttribute("aria-labelledby", b.id);
      return b;
    });
    var wrap = document.createElement("div"); wrap.className = "seg-wrap"; wrap.appendChild(list);
    var head = $(".sec-head", tabs);
    tabs.insertBefore(wrap, head ? head.nextSibling : tabs.firstChild);
    var cur = 0;
    var select = function (i, focus) {
      cur = i;
      btns.forEach(function (b, k) { b.setAttribute("aria-selected", k === i ? "true" : "false"); b.tabIndex = k === i ? 0 : -1; });
      panels.forEach(function (p, k) {
        if (k === i) { p.hidden = false; p.classList.remove("on"); void p.offsetWidth; p.classList.add("on"); } else { p.hidden = true; p.classList.remove("on"); }
      });
      var b = btns[i];
      list.style.setProperty("--x", b.offsetLeft + "px"); list.style.setProperty("--w", b.offsetWidth + "px");
      if (b.scrollIntoView && list.scrollWidth > list.clientWidth) list.scrollTo({ left: b.offsetLeft - 24, behavior: calm ? "auto" : "smooth" });
      if (focus) b.focus();
    };
    list.addEventListener("keydown", function (e) {
      var k = e.key, n = btns.length, i = cur;
      if (k === "ArrowRight") i = (cur + 1) % n; else if (k === "ArrowLeft") i = (cur + n - 1) % n;
      else if (k === "Home") i = 0; else if (k === "End") i = n - 1; else return;
      e.preventDefault(); select(i, true);
    });
    var start = 0, hash = location.hash.slice(1);
    panels.forEach(function (p, i) { if (p.id === hash) start = i; });
    select(start, false);
    window.addEventListener("hashchange", function () {
      var h = location.hash.slice(1);
      panels.forEach(function (p, i) { if (p.id === h) { select(i, false); tabs.scrollIntoView({ behavior: calm ? "auto" : "smooth", block: "start" }); } });
    });
    window.addEventListener("resize", function () { select(cur, false); });
    if (document.fonts && document.fonts.ready) document.fonts.ready.then(function () { select(cur, false); });
  }

  /* Copy buttons. */
  $$("[data-copy]").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var target = $(btn.getAttribute("data-copy"));
      if (!target) return;
      var text = target.textContent.trim();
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

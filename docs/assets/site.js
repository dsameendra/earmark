(function () {
  "use strict";
  var doc = document.documentElement;
  var reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var theme = /[?&]theme=(light|dark)/.exec(location.search);
  if (theme) {
    doc.setAttribute("data-theme", theme[1]);
    // A forced theme (preview links, screenshots) also picks the matching screenshots.
    document.querySelectorAll("picture source[media]").forEach(function (src) { if (theme[1] === "light") src.remove(); else src.media = "all"; });
  }
  var $ = function (s, r) { return (r || document).querySelector(s); };
  var $$ = function (s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); };

  // Nav background and hero parallax
  var nav = $("#nav"), hero = $("#hero-win"), ticking = false;
  function onScroll() {
    if (ticking) return;
    ticking = true;
    requestAnimationFrame(function () {
      var y = window.scrollY || 0;
      if (nav) nav.classList.toggle("scrolled", y > 8);
      if (hero && !reduce && y < 1400) hero.style.transform = "translate3d(0," + (y * -0.05).toFixed(1) + "px,0) scale(" + (1 - Math.min(y, 600) / 600 * 0.03).toFixed(4) + ")";
      ticking = false;
    });
  }
  window.addEventListener("scroll", onScroll, { passive: true });
  onScroll();

  // Split headlines into words that rise in one by one
  $$("[data-words]").forEach(function (el) {
    var n = 0;
    (function walk(node) {
      Array.prototype.slice.call(node.childNodes).forEach(function (c) {
        if (c.nodeType === 3) {
          var frag = document.createDocumentFragment();
          c.textContent.split(/(\s+)/).forEach(function (part) {
            if (!part) return;
            if (/^\s+$/.test(part)) { frag.appendChild(document.createTextNode(part)); return; }
            var w = document.createElement("span");
            w.className = "word"; w.style.setProperty("--w", n++); w.textContent = part; w.setAttribute("aria-hidden", "true");
            frag.appendChild(w);
          });
          c.parentNode.replaceChild(frag, c);
        } else if (c.nodeType === 1) walk(c);
      });
    })(el);
    el.setAttribute("aria-label", el.textContent.replace(/\s+/g, " ").trim());
  });

  // Reveal on scroll
  var io = "IntersectionObserver" in window ? new IntersectionObserver(function (entries) {
    entries.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); } });
  }, { threshold: 0.15, rootMargin: "0px 0px -6% 0px" }) : null;
  $$(".reveal, [data-words]").forEach(function (el) { if (io) io.observe(el); else el.classList.add("in"); });

  // Problem scene: noise turns into text
  var noise = $("#noise");
  if (noise) {
    var seed = 7, rnd = function () { seed = (seed * 16807) % 2147483647; return seed / 2147483647; };
    for (var i = 0; i < 64; i++) {
      var b = document.createElement("i");
      var env = 0.25 + 0.75 * Math.abs(Math.sin(i / 5.3) * Math.cos(i / 11.7));
      b.style.setProperty("--h", Math.round(12 + env * 88 * (0.45 + rnd() * 0.55)) + "%");
      b.style.setProperty("--k", i);
      noise.appendChild(b);
    }
    var prob = $("#problem-scene");
    if (io && prob) {
      var po = new IntersectionObserver(function (es) { es.forEach(function (e) { if (e.isIntersecting) { prob.classList.add("on"); po.disconnect(); } }); }, { threshold: 0.5 });
      po.observe(prob);
    } else if (prob) prob.classList.add("on");
  }

  // Capture chapter: the sticky stage follows the step in view
  var steps = $$(".cap-step"), panels = $$(".cap-panel");
  function activate(n) {
    steps.forEach(function (s, i) { s.classList.toggle("on", i === n); });
    panels.forEach(function (p, i) { p.classList.toggle("on", i === n); });
  }
  if (steps.length && "IntersectionObserver" in window) {
    activate(0);
    var so = new IntersectionObserver(function (es) {
      es.forEach(function (e) { if (e.isIntersecting) activate(steps.indexOf(e.target)); });
    }, { rootMargin: "-45% 0px -45% 0px" });
    steps.forEach(function (s) { so.observe(s); });
  } else activate(0);

  // Hero loop: a real recording, light or dark to match the page, played only while on screen
  $$("video[data-loop]").forEach(function (v) {
    var mq = window.matchMedia("(prefers-color-scheme: dark)");
    var forced = theme ? theme[1] : null;
    function pick() {
      var t = forced || (mq.matches ? "dark" : "light");
      var base = "assets/video/" + v.getAttribute("data-loop") + "-" + t;
      if (v.getAttribute("data-t") === t) return;
      v.setAttribute("data-t", t);
      v.poster = base + ".jpg";
      v.innerHTML = '<source src="' + base + '.webm" type="video/webm"><source src="' + base + '.mp4" type="video/mp4">';
      v.load();
      if (v.getAttribute("data-on") === "1") v.play().catch(function () {});
    }
    pick();
    if (mq.addEventListener) mq.addEventListener("change", pick);
    if (reduce) { v.controls = true; return; }
    if (!io) return;
    new IntersectionObserver(function (es) {
      es.forEach(function (e) {
        v.setAttribute("data-on", e.isIntersecting ? "1" : "0");
        if (e.isIntersecting) v.play().catch(function () {}); else v.pause();
      });
    }, { threshold: 0.35 }).observe(v);
  });

  // Count up
  $$("[data-count]").forEach(function (el) {
    var to = parseInt(el.getAttribute("data-count"), 10), suffix = el.getAttribute("data-suffix") || "";
    if (reduce || !io) { el.textContent = to + suffix; return; }
    var co = new IntersectionObserver(function (es) {
      es.forEach(function (e) {
        if (!e.isIntersecting) return;
        co.disconnect();
        var t0 = performance.now(), dur = 1400;
        (function tick(t) {
          var p = Math.min(1, (t - t0) / dur), eased = 1 - Math.pow(1 - p, 3);
          el.textContent = Math.round(to * eased) + suffix;
          if (p < 1) requestAnimationFrame(tick);
        })(t0);
      });
    }, { threshold: 0.6 });
    co.observe(el);
  });

  // Typing loops (live captions, dictation)
  $$("[data-type]").forEach(function (el) {
    var lines = el.getAttribute("data-type").split("|"), li = 0;
    if (reduce) { el.textContent = lines[0]; return; }
    var visible = false;
    if (io) new IntersectionObserver(function (es) { visible = es[0].isIntersecting; }).observe(el);
    else visible = true;
    function run() {
      var text = lines[li % lines.length], i = 0;
      el.textContent = "";
      (function step() {
        if (!visible) { setTimeout(step, 400); return; }
        el.textContent = text.slice(0, ++i);
        if (i < text.length) setTimeout(step, 38 + Math.random() * 40);
        else { li++; setTimeout(run, 2200); }
      })();
    }
    run();
  });

  // Copy buttons
  $$("[data-copy]").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var text = $(btn.getAttribute("data-copy")).textContent;
      var done = function () { btn.textContent = "Copied"; setTimeout(function () { btn.textContent = "Copy"; }, 1600); };
      if (navigator.clipboard) navigator.clipboard.writeText(text).then(done, function () {});
    });
  });
})();
